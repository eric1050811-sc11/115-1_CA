`ifndef RISCVM_CACHE_MSG_V
`define RISCVM_CACHE_MSG_V

// I-cache: 1 KiB, 2-way, 8 sets, 64 B blocks, LRU
`define IW    2     // # ways
`define IS    8     // # sets
`define IBB   4     // # beats per block 4 x 16 = 64 B
`define IREPL 0     // replacement policy (0: LRU, 1: FIFO, 2: random, 3:tree-PLRU)

// D-cache: 4 KiB, 4-way, 16 sets, 64 B blocks, LRU
// write-validate, single memory channel
// 1-block write buffer, no prefetch
`define DW     4    // # ways
`define DS     16   // # sets
`define DBB    4    // # beats per block 4 x 16 = 64 B
`define DREPL  0    // LRU
`define DWV    1    // write validate
`define DUAL   0    // dual channel (banned, so not used here)
`define DWBUF  1    // write buffer
`define DPF    0    // prefetch
`define DPFPRI 1    // prefetch priority

`endif  /* RISCVM_CACHE_MSG_V */
