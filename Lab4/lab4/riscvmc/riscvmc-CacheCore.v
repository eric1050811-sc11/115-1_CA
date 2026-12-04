`ifndef RISCVM_CACHE_CORE_V
`define RISCVM_CACHE_CORE_V

//========================================================================
// Parameterized blocking cache for Part 2
//========================================================================
// W: # ways
// S: # sets
// BB: # beats per block.
// REPL: 0 = true LRU (per-way rank), 1 = FIFO, 2 = random (LFSR), 3 = tree PLRU
// WV  : 1 = write-validate (full-word store miss allocates without fetching;
//           per-word valid bits, per-beat dirty bits)
// NC  : number of memory channels (1 or 2); channel 1 is meant for a shared port
//       dual port for dcache is banned
//
// Used by both riscvmc_CacheIcache and riscvmc_CacheDcache.

`include "vc-RAMs.v"

module mc_cache #(
  parameter W    = 4,
  parameter S    = 16,
  parameter BB   = 4,
  parameter REPL = 0,
  parameter WV   = 1,
  parameter NC   = 1,
  parameter WBUF = 0,   // 1 = one-block write buffer drained in the background
  parameter PF   = 0,   // next-line prefetch buffer entries (0 = off)
  parameter PFPRI= 1    // 1 = prefetch beats before write-buffer beats
)(
  input            clk,
  input            reset,

  input            memreq_val,
  output reg       memreq_rdy,
  input  [66:0]    memreq_msg,

  output reg       memresp_val,
  input            memresp_rdy,
  output [34:0]    memresp_msg,

  output [NC-1:0]       mreq_val,
  input  [NC-1:0]       mreq_rdy,
  output [NC*165-1:0]   mreq_msg,
  input  [NC-1:0]       mresp_val,
  output [NC-1:0]       mresp_rdy,
  input  [NC*133-1:0]   mresp_msg
);

  //----------------------------------------------------------------------
  // Geometry
  //----------------------------------------------------------------------

  localparam BLKB = 128 * BB;              // block bits
  localparam WPB  = 4 * BB;                // words per block
  localparam OFFB = $clog2(16 * BB);       // byte offset bits
  localparam IDXB = $clog2(S);             // S >= 2
  localparam TAGB = 32 - OFFB - IDXB;
  localparam BIB  = (BB > 1) ? $clog2(BB) : 1;
  localparam WIB  = $clog2(WPB);
  localparam LW   = (W > 1) ? $clog2(W) : 1; // way index bits
  localparam EB   = TAGB + WPB + BB;         // entry: {dmask, vmask, tag}
  localparam RB   = (REPL == 0) ? W * LW                  // LRU
                  : (REPL == 1) ? LW                      // FIFO
                  : (REPL == 3) ? ((W > 1) ? W - 1 : 1)   // tree-LRU
                  : 1;                                    // random
  localparam ROWB = RB + W * EB;
  localparam PFN  = (PF > 0) ? PF : 1;
  localparam PEB  = (PFN > 1) ? $clog2(PFN) : 1;
  localparam FULLB = {BB{1'b1}};

  /*
    Build the reset value of one tag row, set every bit to 0

    bit 175                168 167                       0
    +------------------------+------+------+------+------+
    | rank3 rank2 rank1 rank0| way3 | way2 | way1 | way0 |
    +------------------------+------+------+------+------+
          4 x 2 = 8 bits            4 x 42 = 168 bits

    - W*EB = 4 × 42 = 168: skip all the way entries to reach the ranks.
    - i*LW = i × 2: go to way i's rank.
    - +: LW: 2 bits wide.
  */
  function [ROWB-1:0] rank_init;
    input dummy; // verilog requires at least an input, dummy here
    integer i;
    begin
      rank_init = 0;
      if ( REPL == 0 )
        for ( i = 0; i < W; i = i + 1 )
          rank_init[W*EB + i*LW +: LW] = i;
    end
  endfunction

  localparam [ROWB-1:0] ROW_RESET = rank_init(1'b0);

  //----------------------------------------------------------------------
  // Request registers
  //----------------------------------------------------------------------

  reg         req_type;
  reg  [31:0] req_addr;
  reg  [1:0]  req_len;
  reg  [31:0] req_data;

  wire memreq_en = memreq_val && memreq_rdy;

  always @( posedge clk ) begin
    if ( memreq_en ) begin
      req_type <= memreq_msg[66];
      req_addr <= memreq_msg[65:34];
      req_len  <= memreq_msg[33:32];
      req_data <= memreq_msg[31:0];
    end
  end

  wire [OFFB-1:0] off   = req_addr[OFFB-1:0];
  wire [IDXB-1:0] index = req_addr[OFFB +: IDXB];
  wire [TAGB-1:0] tag   = req_addr[31 -: TAGB];
  wire [WIB-1:0]  word  = req_addr[OFFB-1:2];
  wire [BIB-1:0]  beat  = (BB > 1) ? req_addr[OFFB-1:4] : {BIB{1'b0}};
  wire            full_word = ( req_len == 2'd0 ) && ( req_addr[1:0] == 2'd0 );

  //----------------------------------------------------------------------
  // Arrays
  //----------------------------------------------------------------------

  wire [ROWB-1:0]   trow;
  wire [W*BLKB-1:0] drow;
  reg               tag_wen, data_wen;
  reg  [ROWB-1:0]   trow_w;
  reg  [W*BLKB-1:0] drow_w;

  // tag array
  vc_RAM_rst_1w1r_pf #(ROWB, S, IDXB, ROW_RESET)
  tag_ram
  (
    .clk(clk),
    .reset_p(reset),
    .raddr(index),
    .rdata(trow),
    .wen_p(tag_wen),
    .waddr_p(index),
    .wdata_p(trow_w)
  );

  // data array
  vc_RAM_rst_1w1r_pf #(W*BLKB, S, IDXB, 0)
  data_ram
  (
    .clk(clk),
    .reset_p(reset),
    .raddr(index),
    .rdata(drow),
    .wen_p(data_wen),
    .waddr_p(index),
    .wdata_p(drow_w)
  );

  // Extract LRU field
  wire [RB-1:0] repl = trow[W*EB +: RB];

  // Tag entry extract functions
  function [TAGB-1:0] e_tag;
    input [EB-1:0] e;
    e_tag = e[TAGB-1:0];
  endfunction

  function [WPB-1:0] e_vmask;
    input [EB-1:0] e;
    e_vmask = e[TAGB +: WPB];
  endfunction

  function [BB-1:0] e_dmask;
    input [EB-1:0] e;
    e_dmask = e[TAGB+WPB +: BB];
  endfunction

  //----------------------------------------------------------------------
  // Lookup
  //----------------------------------------------------------------------

  reg  [W-1:0]  alloc;      // alloc[i]: way i in use
  reg  [W-1:0]  match;      // match[i]: way i in use and hit
  reg  [LW-1:0] hway;       // hit way
  reg           any_match;  // at least a way hit
  reg  [LW-1:0] inv_way;    // lowest way not in use
  reg           any_inv;    // at least a way free

  integer i;
  always @(*) begin
    alloc = 0;
    match = 0;
    hway = 0;
    any_match = 0;
    inv_way = 0;
    any_inv = 0;

    for ( i = W-1; i >= 0; i = i - 1 ) begin
      // Extract valid field from tag_ram, and do a bitwise or
      alloc[i] = |e_vmask( trow[i*EB +: EB] );

      // Check if this way hit
      match[i] = alloc[i] && ( e_tag( trow[i*EB +: EB] ) == tag );
      if ( match[i] ) begin
        hway = i;
        any_match = 1'b1;
      end

      // Or is it free?
      if ( !alloc[i] ) begin
        inv_way = i;
        any_inv = 1'b1;
      end
    end
  end

  // Check the hit way
  wire [EB-1:0]   hent   = trow[hway*EB +: EB];     // hit entry
  wire [BLKB-1:0] hblk   = drow[hway*BLKB +: BLKB]; // hit block, extract from data_ram
  wire            hwordv = e_vmask( hent ) >> word; // hit word valid?

  // Final hit signals
  wire load_hit  = any_match && hwordv;                             // load need word valid
  wire store_hit = any_match && ( hwordv || ( WV && full_word ) );  // full word store does not need the word to be valid
  wire hit       = req_type ? store_hit : load_hit;

  //----------------------------------------------------------------------
  // Replacement
  //----------------------------------------------------------------------

  reg [15:0]   lfsr; // linear feedback shift register
  reg [LW-1:0] pol_way; // policy way

  // A simple PRNG
  always @( posedge clk ) begin
    if ( reset )
      lfsr <= 16'hACE1;
    else
      lfsr <= { lfsr[14:0], lfsr[15] ^ lfsr[13] ^ lfsr[12] ^ lfsr[10] };
  end

  // Select the policy way
  integer n, node;
  always @(*) begin
    pol_way = 0;

    if ( REPL == 0 ) begin // LRU
      for ( i = 0; i < W; i = i + 1 )
        if ( repl[i*LW +: LW] == W-1 ) // 2-bit rank: 0 = used most recently, 3 = used longest ago
          pol_way = i;
    end
    else if ( REPL == 1 ) // FIFO
      pol_way = repl[LW-1:0];
    else if ( REPL == 2 ) // Random
      pol_way = lfsr[LW-1:0] % W;
    else begin // Tree-PLRU
      // Node k has children 2k+1, 2k+2; bit = 1 -> go right
      node = 0;
      for ( n = 0; n < LW; n = n + 1 ) begin
        pol_way[LW-1-n] = repl[node];
        node = 2*node + 1 + repl[node];
      end
    end
  end

  // Choose free way as victim when there is one
  // Otherwise, choose by policy way
  wire [LW-1:0] vict_way = any_inv ? inv_way : pol_way;

  // Update replacement state after touching way "a" (way "1", etc... )
  // (fill marks FIFO advance)
  function [RB-1:0] repl_next;
    input [RB-1:0] r;     // old LRU rank
    input [LW-1:0] a;     // target way
    input fill_by_policy; // FIFO only: a block was thrown out
    integer k, nd, lv;
    reg [LW-1:0] ra;
    begin
      repl_next = r;
      if ( REPL == 0 ) begin // LRU
        ra = r[a*LW +: LW]; // target way's old rank
        for ( k = 0; k < W; k = k + 1 )
          if ( k == a )
            repl_next[k*LW +: LW] = 0;    // target way's rank reset to 0
          else if ( r[k*LW +: LW] < ra )  // other ways rank less than old rank
            repl_next[k*LW +: LW] = r[k*LW +: LW] + 1; // rank++
      end
      else if ( REPL == 1 ) begin // FIFO
        if ( fill_by_policy )
          repl_next[LW-1:0] = ( r[LW-1:0] == W-1 ) ? 0 : r[LW-1:0] + 1;
      end
      else if ( REPL == 3 ) begin // Tree-PLRU
        nd = 0;
        for ( lv = LW-1; lv >= 0; lv = lv - 1 ) begin
          repl_next[nd] = !a[lv]; // point away from a
          nd = 2*nd + 1 + a[lv];  // topdown method
        end
      end
    end
  endfunction

  //----------------------------------------------------------------------
  // Store merge / load extract helpers
  //----------------------------------------------------------------------

  function [BLKB-1:0] merge_store;
    input [BLKB-1:0] b; // full block
    input [OFFB-1:0] o; // byte offset
    input [1:0]      l; // length: 00: full 4 B; 01: lowest 1B; 10: lowest 2B; 11: lowest 3B
    input [31:0]     d; // data want to store
    integer k;
    begin
      merge_store = b;
      for ( k = 0; k < 4; k = k + 1 )
        if ( l == 0 || k < l )
          merge_store[(o+k)*8 +: 8] = d[k*8 +: 8]; // update the data to block
    end
  endfunction

  function [31:0] extract;
    input [BLKB-1:0] b; // full block
    input [OFFB-1:0] o; // byte offset
    input [1:0]      l; // length
    begin
      extract = b[o*8 +: 32]; // extract word from block
      if ( l == 1 )
        extract = extract & 32'h000000ff; // mask them if needed
      if ( l == 2 )
        extract = extract & 32'h0000ffff;
      if ( l == 3 )
        extract = extract & 32'h00ffffff;
    end
  endfunction

  // Convert beat mask to word mask, ex:
  // beats:    0    1    0    0
  // words: 0000 1111 0000 0000
  function [WPB-1:0] beats2words;
    input [BB-1:0] m;
    integer k;
    begin
      for ( k = 0; k < WPB; k = k + 1 )
        beats2words[k] = m[k/4];
    end
  endfunction

  //----------------------------------------------------------------------
  // FSM
  //----------------------------------------------------------------------

  localparam IDLE = 3'd0;
  localparam LOOKUP = 3'd1;
  localparam MEM = 3'd2;
  localparam UPDATE = 3'd3;
  localparam DONE = 3'd4;

  reg [2:0] state, state_n;

  // miss plan (latched when leaving LOOKUP)
  reg [LW-1:0]   t_way;      // target way
  reg            keep_old;   // partial fill of a present line
  reg            by_policy;  // victim chosen by policy (FIFO advance)
  reg [WPB-1:0]  fetch_w;    // words that will be fetched
  reg [WPB-1:0]  wbm;        // pending write-back words
  reg [BB-1:0]   fm;         // pending fetch beats
  reg [TAGB-1:0] v_tag;
  reg [BLKB-1:0] rbuf;       // refill beats
  reg [31:0]     resp_hold;

  // plan computed in LOOKUP, p means plan
  wire [LW-1:0]   p_way     = any_match ? hway : vict_way;                // which target way
  wire [EB-1:0]   p_ent     = trow[p_way*EB +: EB];                       // target entry
  wire [BLKB-1:0] vblk_live = drow[p_way*BLKB +: BLKB];                   // target block
  wire            p_keep    = any_match;                                  // block is there but the word missing
  wire            p_nofetch = !any_match && WV && req_type && full_word;  // can skip the fetch
  wire [BB-1:0]   p_fm_all  = {BB{1'b1}};                                 // fetch for all beats
  wire [WPB-1:0]  p_vm      = e_vmask( p_ent );                           // valid mask of target entry
  reg  [BB-1:0]   p_fm;                                                   // which beat to fetch

  always @(*) begin
    p_fm = 0;
    if ( p_keep ) begin
      for ( i = 0; i < BB; i = i + 1 )
        p_fm[i] = ~(&p_vm[4*i +: 4]); // 1 means some word in the beat is missing
    end
    else if ( !p_nofetch )
      p_fm = p_fm_all;  // just fetch all
  end

  wire [WPB-1:0] p_wbm = p_keep ? {WPB{1'b0}} // which word to writeback
                       : ( e_vmask( p_ent ) & beats2words( e_dmask( p_ent ) ) );
  wire [31:0]    p_vaddr = { e_tag( p_ent ), index, {OFFB{1'b0}} }; // old block's address

  //----------------------------------------------------------------------
  // Prefetch buffer: PFN blocks, data in one vc_RAM per beat column
  // If you load block X, it fetches block X+1 into a side buffer.
  //----------------------------------------------------------------------

  reg  [PFN-1:0]    pb_v;       // is this prefetch slot in use
  reg  [PFN*32-1:0] pb_addr;    // block address for all slots
  reg  [PFN*BB-1:0] pb_need;    // beats not yet requested
  reg  [PFN*BB-1:0] pb_got;     // beats arrived
  reg  [PFN-1:0]    pb_gen;     // 1-bit version number
  reg  [PEB-1:0]    pb_rr;      // which slot to reuse next when all in use

  reg               use_pb;     // the miss gets its block from prefetch buffer
  reg  [PEB-1:0]    use_e;      // which slot

  wire [BLKB-1:0]   pb_row;     // the block read from use_e
  reg               pb_we;
  reg  [BIB-1:0]    pb_wbeat;   // which beat
  reg  [PEB-1:0]    pb_wrow;    // which slot
  reg  [127:0]      pb_wdata;   // data to write

  genvar gb;
  generate
    for ( gb = 0; gb < BB; gb = gb + 1 ) begin : g_pb
      vc_RAM_rst_1w1r_pf #(128, PFN, PEB, 0)
      pb_ram
      (
        .clk(clk),
        .reset_p(reset),
        .raddr(use_e),
        .rdata(pb_row[gb*128 +: 128]),
        .wen_p(pb_we && pb_wbeat == gb),
        .waddr_p(pb_wrow),
        .wdata_p(pb_wdata)
      );
    end
  endgenerate

  reg [PFN-1:0] pb_match;     // demand block present in the buffer
  reg [PEB-1:0] pb_me;
  reg [PFN-1:0] pb_vict;      // entries holding the dirty victim block

  always @(*) begin
    pb_match = 0;
    pb_me = 0;
    pb_vict = 0;
    for ( i = PFN-1; i >= 0; i = i - 1 ) begin
      pb_match[i] = PF > 0 && pb_v[i] && pb_addr[i*32 +: 32] == base_addr;
      pb_vict[i]  = pb_v[i] && pb_addr[i*32 +: 32] == p_vaddr;
      if ( pb_match[i] )
        pb_me = i;
    end
  end
  wire p_pbhit = ( pb_match != 0 ) && !p_keep && ( p_fm == FULLB );

  //----------------------------------------------------------------------
  // Memory channels
  //----------------------------------------------------------------------

  reg [NC-1:0]     ch_pend;     // request waiting for rdy
  reg [NC-1:0]     ch_busy;     // request outstanding (incl. pend)
  reg [NC-1:0]     ch_read;     // 1: read, 0: write
  reg [NC*BIB-1:0] ch_beat;     // which beat
  reg [NC*165-1:0] ch_msg;
  reg [NC-1:0]     ch_pf;       // prefetch
  reg [NC*PEB-1:0] ch_pe;       // prefetch
  reg [NC-1:0]     ch_pg;       // prefetch

  assign mreq_val  = ch_pend;
  assign mreq_msg  = ch_msg;

  // only one prefetch beat can be written per cycle
  reg [NC-1:0] rdy_c;
  integer ci;
  always @(*) begin
    rdy_c = ch_busy & ~ch_pend;
    for ( ci = 1; ci < NC; ci = ci + 1 )
      if ( ch_pf[ci] && ch_pf[0] && rdy_c[0] && mresp_val[0] )
        rdy_c[ci] = 1'b0;
  end
  assign mresp_rdy = rdy_c;

  //----------------------------------------------------------------------
  // Write buffer (data kept in a 1-entry vc_RAM) (writeback buffer)
  //----------------------------------------------------------------------

  reg  [WPB-1:0]  wb_pend;  // words still to be written
  reg  [31:0]     wb_addr;  // block address
  reg  [NC-1:0]   ch_wbuf;  // channel carries a write-buffer job
  wire [BLKB-1:0] wb_data;
  wire            wb_cap;   // capture victim this cycle

  vc_RAM_rst_1w1r_pf #(BLKB, 1, 1, 0)
  wb_ram
  (
    .clk(clk),
    .reset_p(reset),
    .raddr(1'b0),
    .rdata(wb_data),
    .wen_p(wb_cap),
    .waddr_p(1'b0),
    .wdata_p(vblk_live)
  );

  wire wb_active = ( wb_pend != 0 ) || ( ( ch_busy & ch_wbuf ) != 0 );
  wire rd_block  = wb_active && ( wb_addr == base_addr );   // stale-memory hazard
  assign wb_cap = WBUF && state == LOOKUP && !hit && ( p_wbm != 0 ) && !wb_active;

  //----------------------------------------------------------------------
  // Next job selection, pick a pending memory request
  // 1. save old block
  // 2. fetch new block
  // 3. prefetch
  // 4. write buffer writeback
  //----------------------------------------------------------------------

  reg            job_wb;    // job is a write
  reg            job_rd;    // job is a read
  reg            job_any;   // there is a job
  reg            job_bg;    // job is write buffer writeback
  reg            job_pf;    // prefetch
  reg [BIB-1:0]  job_beat;  // which beat
  reg [1:0]      job_w0;    // first word in that beat
  reg [2:0]      job_run;   // how many words in a row
  reg [WPB-1:0]  job_clear; // which words to cross off the todo list
  reg [PEB-1:0]  job_pe;    // prefetch

  reg [BIB-1:0]  crit;
  reg            pf_ok, wbg_ok;
  reg [PEB-1:0]  pf_e;
  reg [BIB-1:0]  pf_b;

  integer b, k2, found, e2;
  always @(*) begin
    job_wb = 0;
    job_rd = 0;
    job_bg = 0;
    job_pf = 0;
    job_beat = 0;
    job_w0 = 0;
    job_run = 0;
    job_clear = 0;
    found = 0;
    job_pe = 0;

    // background candidates
    pf_ok = 0;
    pf_e = 0;
    pf_b = 0;

    // Find a prefetch slot that still need beats
    for ( e2 = PFN-1; e2 >= 0; e2 = e2 - 1 ) begin
      if ( PF > 0 && pb_v[e2] && pb_need[e2*BB +: BB] != 0
           && !( wb_active && wb_addr == pb_addr[e2*32 +: 32] ) ) begin
        pf_ok = 1; // found a slot
        pf_e = e2; // which slot
      end
    end

    // Find the first beat still needed in that slot
    for ( k2 = BB-1; k2 >= 0; k2 = k2 - 1 ) begin
      if ( pb_need[pf_e*BB + k2] )
        pf_b = k2;
    end

    wbg_ok = ( wb_pend != 0 ); // check whether the write buffer is waiting

    // Does the current miss have words to save?
    for ( k2 = WPB-1; k2 >= 0; k2 = k2 - 1 ) begin // lowest word wins
      if ( state == MEM && wbm[k2] )
        found = k2 + 1;
    end

    // Otherwise, fetch for current miss
    if ( found == 0 && state == MEM && fm != 0 && !rd_block ) begin
      for ( k2 = BB-1; k2 >= 0; k2 = k2 - 1 ) begin
        b = ( crit + k2 ) % BB; // start from the beat the processor want
        if ( fm[b] ) begin
          job_rd = 1;
          job_beat = b;
        end
      end
    end
    else if ( found == 0 ) begin // else, background work
      if ( pf_ok && ( PFPRI || !wbg_ok ) ) begin // PFPRI decide which go first
        job_pf = 1;
        job_rd = 1;
        job_pe = pf_e;
        job_beat = pf_b;
      end
      else if ( wbg_ok ) begin
        for ( k2 = WPB-1; k2 >= 0; k2 = k2 - 1 )
          if ( wb_pend[k2] )
            found = k2 + 1;
        job_bg = 1;
      end
    end

    // Build the write
    if ( found != 0 ) begin // the job is a write
      job_wb   = 1;
      job_beat = (found-1) / 4; // which beat
      job_w0   = (found-1) % 4; // first word inside it
      job_run  = 0;
      for ( k2 = 0; k2 < 4; k2 = k2 + 1 )
        if ( k2 >= job_w0 &&                // not before the first word
             ( k2 == job_run + job_w0 ) &&  // right after the last one counted
             ( job_bg ? wb_pend[job_beat*4 + k2] : wbm[job_beat*4 + k2] ) /* it needs saving */ ) begin
          job_run = job_run + 1;
          job_clear[job_beat*4 + k2] = 1'b1;
        end
    end

    // Is there any job?
    job_any = job_wb || job_rd;
  end

  wire [31:0] base_addr = { req_addr[31:OFFB], {OFFB{1'b0}} };
  wire [31:0] vict_addr = { v_tag, index, {OFFB{1'b0}} };

  wire [BLKB-1:0] vblk  = drow[t_way*BLKB +: BLKB];     // RAM untouched until UPDATE
  wire [BLKB-1:0] wsrc  = job_bg ? wb_data : vblk;      // to mem write source
  wire [31:0]     wbase = job_bg ? wb_addr : vict_addr; // to mem write base addr

  // Build the request to memory
  wire [3:0]   job_len   = { job_run[1:0], 2'b00 };     // run 4 -> 0 (full beat)
  wire [127:0] job_wdat  = wsrc[job_beat*128 +: 128] >> ( job_w0*32 );
  wire [31:0]  job_waddr = wbase + job_beat*16 + job_w0*4;
  wire [31:0]  job_raddr = ( job_pf ? pb_addr[job_pe*32 +: 32] : base_addr ) + job_beat*16; // read always get the whole beat
  wire [164:0] job_msg   = job_wb ? { 1'b1, job_waddr, job_len, job_wdat }
                         : { 1'b0, job_raddr, 4'd0, 128'b0 };

  // Find the lowest free channel
  reg [NC-1:0] give;
  always @(*) begin
    give = 0;
    for ( i = NC-1; i >= 0; i = i - 1 )
      if ( !ch_busy[i] ) // the channel is free
        give = ( 1 << i );
    if ( !job_any )
      give = 0;
  end

  // engine done
  wire eng_done = ( wbm == 0 ) &&                                   // no old words left to save
                  ( fm == 0 ) &&                                    // no beats left to fetch
                  ( ( ch_busy & ~ch_wbuf & ~ch_pf ) == 0 ) &&       // no reply for this miss is still coming
                  ( !use_pb || pb_got[use_e*BB +: BB] == FULLB );   // if the block comes from prefetch, all its beats have arrived

  // Build channel signals
  always @( posedge clk ) begin
    if ( reset ) begin
      ch_pend <= 0;
      ch_busy <= 0;
      ch_wbuf <= 0;
      ch_pf <= 0;
    end
    else begin
      for ( i = 0; i < NC; i = i + 1 ) begin
        if ( give[i] ) begin
          ch_pend[i] <= 1'b1;
          ch_busy[i] <= 1'b1;
          ch_read[i] <= job_rd;
          ch_wbuf[i] <= job_bg;
          ch_pf[i]   <= job_pf;
          ch_pe[i*PEB +: PEB] <= job_pe;
          ch_pg[i]   <= pb_gen[job_pe];
          ch_beat[i*BIB +: BIB] <= job_beat;
          ch_msg[i*165 +: 165]  <= job_msg;
        end

        if ( ch_pend[i] && mreq_rdy[i] )
          ch_pend[i] <= 1'b0;

        if ( mresp_rdy[i] && mresp_val[i] ) begin
          ch_busy[i] <= 1'b0;
          if ( ch_read[i] && !ch_pf[i] )
            rbuf[ ch_beat[i*BIB +: BIB]*128 +: 128 ] <= mresp_msg[i*133 +: 128];
        end
      end
    end
  end

  // Prefetch
  always @(*) begin
    pb_we = 0;
    pb_wbeat = 0;
    pb_wrow = 0;
    pb_wdata = 0;

    for ( ci = NC-1; ci >= 0; ci = ci - 1 ) begin
      if ( ch_pf[ci] && mresp_rdy[ci] && mresp_val[ci]
           && pb_v[ch_pe[ci*PEB +: PEB]] && pb_gen[ch_pe[ci*PEB +: PEB]] == ch_pg[ci] ) begin
        pb_we    = 1'b1;
        pb_wbeat = ch_beat[ci*BIB +: BIB];
        pb_wrow  = ch_pe[ci*PEB +: PEB];
        pb_wdata = mresp_msg[ci*133 +: 128];
      end
    end
  end

  //----------------------------------------------------------------------
  // Update values
  //----------------------------------------------------------------------

  // Extract from target way
  wire [EB-1:0]   t_ent = trow[t_way*EB +: EB];     // target tag entry
  wire [BLKB-1:0] t_blk = drow[t_way*BLKB +: BLKB]; // target block
  wire [WPB-1:0]  t_vm  = e_vmask( t_ent );         // target valid

  // Build the block
  reg [BLKB-1:0] fill_blk;
  always @(*) begin
    for ( i = 0; i < WPB; i = i + 1 )
      fill_blk[i*32 +: 32] = ( keep_old && t_vm[i] ) ? t_blk[i*32 +: 32]  // keep the old word
                           : use_pb ? pb_row[i*32 +: 32]  // grab from prefetch
                           : rbuf[i*32 +: 32];            // grab from the beat just fetch
  end

  // Build the new entry and block
  wire [BLKB-1:0] new_blk   = req_type ? merge_store( fill_blk, off, req_len, req_data ) : fill_blk;
  wire [WPB-1:0]  new_vmask = ( keep_old ? e_vmask( t_ent ) : {WPB{1'b0}} ) | fetch_w
                            | ( ( req_type && full_word ) ? ( {{WPB-1{1'b0}},1'b1} << word ) : {WPB{1'b0}} );
  wire [BB-1:0]   new_dmask = ( keep_old ? e_dmask( t_ent ) : {BB{1'b0}} )
                            | ( req_type ? ( {{BB-1{1'b0}},1'b1} << beat ) : {BB{1'b0}} );
  wire [EB-1:0]   new_ent   = { new_dmask, new_vmask, tag };

  // Store hit values, sh means store hit
  wire [BLKB-1:0] sh_blk   = merge_store( hblk, off, req_len, req_data );
  wire [WPB-1:0]  sh_vmask = e_vmask( hent ) | ( full_word ? ( {{WPB-1{1'b0}},1'b1} << word ) : {WPB{1'b0}} );
  wire [BB-1:0]   sh_dmask = e_dmask( hent ) | ( {{BB-1{1'b0}},1'b1} << beat );
  wire [EB-1:0]   sh_ent   = { sh_dmask, sh_vmask, tag };

  // Extract the word that return
  wire [31:0] hit_word  = extract( hblk, off, req_len );
  wire [31:0] fill_word = extract( new_blk, off, req_len );

  // Build the response message
  reg [31:0] resp_data;
  assign memresp_msg = { req_type, req_len, resp_data };

  //----------------------------------------------------------------------
  // FSM
  // - IDLE: waiting for a request
  // - LOOKUP: check hit/miss, hit go to IDLE/LOOKUP
  // - MEM: wait for memory job
  // - UPDATE: write the new block and send the reply
  // - DONE: keep the reply until processor take it
  //----------------------------------------------------------------------

  always @(*) begin
    state_n     = state;
    memreq_rdy  = 1'b0;
    memresp_val = 1'b0;
    resp_data   = resp_hold;
    tag_wen     = 1'b0;
    data_wen    = 1'b0;
    trow_w      = trow;
    drow_w      = drow;

    case ( state )
      IDLE: begin
        memreq_rdy = 1'b1;
        if ( memreq_val ) // a request arrives
          state_n = LOOKUP;
      end
      LOOKUP: begin
        if ( hit ) begin
          memresp_val = 1'b1;
          resp_data   = hit_word;
          memreq_rdy  = memresp_rdy;

          if ( req_type ) begin
            data_wen = 1'b1;
            drow_w[hway*BLKB +: BLKB] = sh_blk;
            tag_wen  = 1'b1;
            trow_w[hway*EB +: EB] = sh_ent;
            trow_w[W*EB +: RB]    = repl_next( repl, hway, 1'b0 );
          end
          else if ( REPL == 0 || REPL == 3 ) begin
            tag_wen = 1'b1;
            trow_w[W*EB +: RB] = repl_next( repl, hway, 1'b0 );
          end

          if ( memresp_rdy )
            state_n = memreq_val ? LOOKUP : IDLE; // allow back2back request on hit
        end
        else
          state_n = MEM; // miss, go to MEM
      end
      MEM: begin
        if ( eng_done ) // just wait here until mem finish
          state_n = UPDATE;
      end
      UPDATE: begin
        data_wen = 1'b1;
        drow_w[t_way*BLKB +: BLKB] = new_blk;
        tag_wen  = 1'b1;
        trow_w[t_way*EB +: EB] = new_ent;
        trow_w[W*EB +: RB]     = repl_next( repl, t_way, by_policy );
        memresp_val = 1'b1;
        resp_data   = fill_word;
        memreq_rdy  = memresp_rdy;

        state_n     = memresp_rdy ? ( memreq_val ? LOOKUP : IDLE ) : DONE;
      end
      DONE: begin
        memresp_val = 1'b1;
        memreq_rdy  = memresp_rdy;
        if ( memresp_rdy )
          state_n = memreq_val ? LOOKUP : IDLE;
      end
    endcase
  end

  always @( posedge clk ) begin
    if ( reset ) begin
      state <= IDLE;
      wbm   <= 0;
      wb_pend <= 0;
      fm    <= 0;
    end
    else begin
      state <= state_n;
      if ( state == LOOKUP && !hit ) begin
        t_way     <= p_way;
        keep_old  <= p_keep;
        by_policy <= !any_match && !any_inv;
        fm        <= p_pbhit ? {BB{1'b0}} : p_fm;
        use_pb    <= p_pbhit;
        use_e     <= pb_me;
        fetch_w   <= beats2words( p_fm );
        wbm       <= wb_cap ? {WPB{1'b0}} : p_wbm;
        v_tag     <= e_tag( p_ent );
        crit      <= beat;
      end
      else if ( state == MEM ) begin
        if ( job_wb && !job_bg && |give ) wbm <= wbm & ~job_clear;
        if ( job_rd && !job_pf && |give ) fm  <= fm & ~( {{BB-1{1'b0}},1'b1} << job_beat );
      end
      if ( state == UPDATE ) resp_hold <= fill_word;
      if ( wb_cap ) begin
        wb_pend <= p_wbm;
        wb_addr <= { e_tag( p_ent ), index, {OFFB{1'b0}} };
      end
      else if ( job_bg && |give ) wb_pend <= wb_pend & ~job_clear;
    end
  end

  // prefetch buffer bookkeeping
  wire [31:0] pf_next  = base_addr + 16*BB;
  reg  [PFN-1:0] pb_has_next;
  reg  [PFN-1:0] pb_fly;          // entry has beats in flight
  reg            pb_any_inv;
  reg  [PEB-1:0] pb_inv_e;

  always @(*) begin
    pb_has_next = 0; pb_any_inv = 0; pb_inv_e = 0; pb_fly = 0;
    for ( ci = 0; ci < NC; ci = ci + 1 )
      if ( ch_busy[ci] && ch_pf[ci] ) pb_fly[ch_pe[ci*PEB +: PEB]] = 1'b1;
    for ( i = PFN-1; i >= 0; i = i - 1 ) begin
      pb_has_next[i] = pb_v[i] && pb_addr[i*32 +: 32] == pf_next;
      if ( !pb_v[i] && !pb_fly[i] ) begin pb_any_inv = 1; pb_inv_e = i; end
    end
  end

  // never reuse an entry whose old beats are still in flight
  wire [PEB-1:0] pf_tgt = use_pb ? use_e : pb_any_inv ? pb_inv_e : pb_rr;
  wire pf_alloc = PF > 0 && state == UPDATE && !req_type && !keep_old && ( fetch_w == {WPB{1'b1}} )
                  && ( pb_has_next == 0 ) && !( wb_active && wb_addr == pf_next ) && !pb_fly[pf_tgt];

  always @( posedge clk ) begin
    if ( reset || PF == 0 ) begin
      pb_v <= 0; pb_gen <= 0; pb_rr <= 0; pb_need <= 0; pb_got <= 0;
    end
    else begin
      if ( job_pf && |give ) pb_need[job_pe*BB + job_beat] <= 1'b0;
      if ( pb_we ) pb_got[pb_wrow*BB + pb_wbeat] <= 1'b1;
      if ( state == LOOKUP && !hit && p_wbm != 0 )
        for ( i = 0; i < PFN; i = i + 1 )
          if ( pb_vict[i] ) begin pb_v[i] <= 1'b0; pb_gen[i] <= ~pb_gen[i]; end
      if ( state == UPDATE ) begin
        if ( use_pb ) begin pb_v[use_e] <= 1'b0; pb_gen[use_e] <= ~pb_gen[use_e]; end
        if ( pf_alloc ) begin
          pb_v[pf_tgt]   <= 1'b1;
          pb_gen[pf_tgt] <= ~pb_gen[pf_tgt];
          pb_addr[pf_tgt*32 +: 32] <= pf_next;
          pb_need[pf_tgt*BB +: BB] <= {BB{1'b1}};
          pb_got[pf_tgt*BB +: BB]  <= {BB{1'b0}};
          if ( !use_pb && !pb_any_inv ) pb_rr <= ( pb_rr == PFN-1 ) ? 0 : pb_rr + 1;
        end
      end
    end
  end

endmodule

`endif  /* RISCVM_CACHE_CORE_V */
