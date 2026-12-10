//============================================================================
//  board_template.sv - IremM75 board template (NOT in files.qip, never compiled).
//  Copyright (C) 2026 Rodimus
//
//  Boards never instantiate a CPU, sound chip, ROM store or board RAM. Drive the pool ports. Copy this file to start a board.
//  Pools: rtl/iremm75_dispatcher.sv (chip_pool_pkg slots, Shared ROM blocks, Shared RAM pool rpool).
//  Boards go in rtl/boards/<board>/; replace the board's tie-off in the dispatcher.
//  CRT Flip is mandatory: crt_flip mirrors the picture 180 degrees inside the board (HDMI follows).
//
//  Pool ports (dispatcher slot -> port here):
//    z80_0     main CPU                  z80_0_i / z80_0_o          chip_pool_pkg::z80w_i_t / z80w_o_t
//    z80_1     sound CPU                 z80_1_i / z80_1_o          chip_pool_pkg::z80w_i_t / z80w_o_t
//    ym2151_0  M75 / M77 / M80 FM        ym2151_0_i / ym2151_0_o    chip_pool_pkg::ym2151_i_t / ym2151_o_t
//    ym2203_0  Duintronic / Bowmen FM 1  ym2203_0_i / ym2203_0_o    chip_pool_pkg::ym2203sv_i_t / ym2203sv_o_t
//    ym2203_1  Duintronic / Bowmen FM 2  ym2203_1_i / ym2203_1_o    chip_pool_pkg::ym2203sv_i_t / ym2203sv_o_t
//    (m68705r3_0, captainx MCU: no chip model yet, no port)
//    ROM store port A (main CPU)  rom0_a / rom0_d,  port B (sound CPU)  rom1_a / rom1_d   (index-0 byte address,
//      one clock to data; layout in tools/gen_mra.py)
//    RAM pool  pr_i / pr_o [RAM_BLOCKS = 9]: block map in the dispatcher
//    DDR3 (off-chip regions m72 / chars / sprites / bgtiles / tiles, index-0 byte address, ddr_rom row + byte
//      ports): ddr_* below, from the top level's ddr_rom (index-0 mirror), muxed by variant in the dispatcher.
//      Several fetch clients in one board share the row port through rom_rows (rtl/ram_rom, master).
//  A board leaves the chip slots it does not use at their idle values (see the dispatcher's *_IDLE).
//============================================================================

module board_template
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

assign z80_0_i       = {1'b0, 1'b1, 1'b1, 1'b1, 8'h00};
assign z80_1_i       = {1'b0, 1'b1, 1'b1, 1'b1, 8'h00};
assign ym2151_0_i    = {1'b1, 1'b0, 1'b1, 1'b1, 1'b1, 1'b0, 8'h00, 1'b0};
assign ym2203_0_i    = {1'b1, 1'b0, 1'b0, 1'b1, 1'b1, 1'b1, 1'b0, 8'h00, 8'hFF, 8'hFF};
assign ym2203_1_i    = {1'b1, 1'b0, 1'b0, 1'b1, 1'b1, 1'b1, 1'b0, 8'h00, 8'hFF, 8'hFF};
assign rom0_a        = '0;
assign rom1_a        = '0;
assign ddr_row_req   = 1'b0;
assign ddr_row_addr  = '0;
assign ddr_byte_en   = 1'b0;
assign ddr_byte_addr = '0;
assign ce_pix        = 1'b0;
assign video_r       = 8'd0;
assign video_g       = 8'd0;
assign video_b       = 8'd0;
assign video_hs      = 1'b0;
assign video_vs      = 1'b0;
assign video_hblank  = 1'b1;
assign video_vblank  = 1'b1;
assign audio_l       = 16'sd0;
assign audio_r       = 16'sd0;
assign hs_data_out   = 8'd0;
assign pr_i          = '0;

endmodule
