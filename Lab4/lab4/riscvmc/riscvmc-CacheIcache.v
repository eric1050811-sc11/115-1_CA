`ifndef RISCVM_CACHE_ICACHE_V
`define RISCVM_CACHE_ICACHE_V

`include "riscvmc-CacheMsg.v"
`include "riscvmc-CacheCore.v"

//========================================================================
// I-cache: mc_cache with the I-cache parameters (riscvmc-CacheMsg.v),
// read-only use, one memory channel
//========================================================================

module riscvmc_CacheIcache (
    input                                  clk,
    input                                  reset,

    input                                  memreq_val,
    output                                 memreq_rdy,
    input  [`VC_MEM_REQ_MSG_SZ(32,32)-1:0] memreq_msg,

    output                                 memresp_val,
    input                                  memresp_rdy,
    output [`VC_MEM_RESP_MSG_SZ(32)-1:0]   memresp_msg,

    output                                 cachereq_val,
    input                                  cachereq_rdy,
    output [`VC_MEM_REQ_MSG_SZ(32,128)-1:0] cachereq_msg,

    input                                  cacheresp_val,
    output                                 cacheresp_rdy,
    input  [`VC_MEM_RESP_MSG_SZ(128)-1:0]  cacheresp_msg
);

  mc_cache #(
    .W    (`IW),    // # ways
    .S    (`IS),    // # sets
    .BB   (`IBB),   // # beats per block
    .REPL (`IREPL), // replacement policy
    .WV   (0),      // write validate
    .NC   (1)       // # memory channels
  ) cache (
    .clk         (clk),
    .reset       (reset),
    .memreq_val  (memreq_val),
    .memreq_rdy  (memreq_rdy),
    .memreq_msg  (memreq_msg),
    .memresp_val (memresp_val),
    .memresp_rdy (memresp_rdy),
    .memresp_msg (memresp_msg),
    .mreq_val    (cachereq_val),
    .mreq_rdy    (cachereq_rdy),
    .mreq_msg    (cachereq_msg),
    .mresp_val   (cacheresp_val),
    .mresp_rdy   (cacheresp_rdy),
    .mresp_msg   (cacheresp_msg)
  );

endmodule

`endif  /* RISCVM_CACHE_ICACHE_V */
