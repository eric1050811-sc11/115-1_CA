# Part 2 (MyCache) exploration — results

Public benchmark: `ubmark-cache-public`, non-random sim, fixed 50-cycle memory delay.
Score bands: < 2.5M cycles = 15 pts.

## Headline

Each cache uses only its own memory port (I$ = port 0, D$ = port 1), as the TA requires.

| Design | Cycles | vs Part 1 copy |
|--------|--------|----------------|
| Part 1 design (2-way D$)      | 16,576,513 |  1.0x |
| 4-way LRU D$ 4 KiB, 1 KiB I$  |  1,998,860 |  8.3x |
| + write-validate              |  1,442,225 | 11.5x |
| **+ 1-block background write buffer (final)** | **1,206,355** | **13.7x** |
| (removed) + 1-block next-line prefetch | 1,149,749 | 14.4x |

Final design (prefetch code removed, write-buffer ordering fix applied) verified with the official
iverilog Makefile flow on 2026-12-05, 95/95 runs passed, with the same cycle counts as before both
changes:

- `check-asm-riscvmc` 43/43
- `check-asm-rand-riscvmc` 43/43
- `run-bmark-riscvmc` 4/4
- `run-bmark-rand-riscvmc` 4/4
- `run-cachestress-riscvmc` PASSED (1,206,355 cycles)

## Why the benchmark behaves this way

- `sensor_a`, `sensor_b`, `output` are 32 KiB each, so `a[i]`, `b[i]`, `out[i]` map to the
  same set in any cache <= 32 KiB. A 2-way cache thrashes on every access; 4 ways are needed
  (3 streams + the 1 KiB correction table).
- The memory model is not pipelined: each 16 B beat costs ~52 cycles per port, and a port
  cannot overlap beats. So the cost is dominated by *how many beats move*, not by block size.
- `num_cycles` counts the whole program, including the init loop that writes all three arrays.
- The total working set (~97 KiB) never fits, so capacity beyond 4 ways does not help.

## Sweeps

### One port per cache (final rules)

All with write-validate and the write buffer, unless noted. The prefetch rows were measured with a
next-line prefetch buffer that has since been removed from the code (see Final design).

| D$ variant | Cycles |
|------------|--------|
| **4-way, 16 sets, 64 B (final)**    | **1,206,355** |
| 5-way, 16 sets, 64 B (5 KiB)            | 1,203,988 |
| 8-way, 8 sets, 64 B                     | 1,206,159 |
| 4-way, 32 sets, 32 B                    | 1,227,927 |
| 4-way, 8 sets, 128 B                    | 1,238,024 |
| write-validate only (no write buffer)   | 1,442,225 |
| (removed) + 1-block prefetch                      | 1,149,749 |
| (removed) + 4-block prefetch                      | 1,149,793 |
| (removed) + 1-block prefetch, write buffer first  | 1,152,588 |
| (removed) 1-block prefetch without write buffer   | 1,272,767 |
| (removed) 4-way, 32 sets, 32 B + 1-block prefetch | 1,376,743 |

### Earlier sweeps (with the D$ also using port 0, which is not allowed)

Measured before the TA's answer, with write-validate and the second channel, before the write
buffer and prefetch. Only the ranking is useful now.

| Variable | Result (cycles) |
|----------|-----------------|
| Replacement: LRU / tree-PLRU / FIFO / random | 893K / 893K / 968K / 1.33M      |
| Associativity (4 KiB D$): 1 / 2 / 4 / 8 ways | >5M / >5M / 893K / 893K         |
| 6-way 6 KiB D$                               | 892K (no gain)                  |
| Block size: 16 / 32 / 64 / 128 B             | 1.46M / 909K / 893K / 914K      |
| I$ 512 B direct-mapped / 2-way               | 2.68M (loop doesn't fit) / 893K |

## Final design (riscvmc)

One parameterized blocking cache `mc_cache` used for both caches (Part 1 FSM style:
IDLE / LOOKUP / MEM / UPDATE / DONE). Settings are in `riscvmc-CacheMsg.v`.

- I$: 1 KiB, 2-way, 8 sets, 64 B blocks, LRU, connected to port 0 only.
- D$: 4 KiB, 4-way, 16 sets, 64 B blocks, true LRU (per-way rank stored in the tag RAM row),
  connected to port 1 only.
- Load and store hits complete in one cycle and can be back-to-back (Part 1 needed
  UPDATE+DONE for store hits).
- Write-validate (allowed by the TA): a full-word store miss allocates without fetching.
  Per-word valid bits and per-beat dirty bits live in the tag RAM. A later load to an invalid
  word fetches only the missing beats and merges. Write-back writes only valid words of dirty
  beats (contiguous runs, using the `len` field).
- Critical-beat-first ordering for refills.
- Write buffer: a dirty victim is copied (1 cycle) into a 1-block buffer and drained in the
  background; a refill of the same block waits until the buffer's writes have completed. A
  full-word store miss to that block also fetches (and so waits) instead of skipping the fetch
  (`p_nofetch ... && !rd_block`), so a block is never in the cache and the buffer at once.
- Turned off: the second memory channel (`DUAL 0`, not allowed by the TA).
- Removed: the next-line prefetch buffer. The TA later confirmed prefetching is allowed if its
  buffer counts toward the 7 KiB, but our slot table (address, valid, needed and received beats)
  was in registers, which Section 3.5 likely forbids for lasting tables; it also gained only ~5%
  on `cachestress` and made bin-search slower in an earlier version.

Storage (data only):

| Array | Bytes | Used? |
|-------|-------|-------|
| D$ data            | 4,096 | yes |
| I$ data            | 1,024 | yes |
| D$ write buffer    |    64 | yes |
| I$ write buffer    |    64 | no (built, never written) |
| **Total built**    | **5,248** | <= 7,168 |

Used storage is 5,184 B. Building the write buffer only when `WBUF` is 1 would make the built size
5,184 B too.

## Other benchmarks (final config, cycles)

| | Part 1 (`All`) | final | final, random delay |
|---|--------------|-------|---------------------|
| vvadd         | 12,532 | 10,837 | 11,315 |
| bin-search    | 11,681 | 11,571 | 10,645 |
| cmplx-mult    | 21,119 | 17,480 | 16,645 |
| masked-filter | 45,563 | 34,814 | 34,317 |

## Verification

- Full system, official Makefile flow: 43/43 asm, 4 benchmarks + cachestress, both normal and
  random-delay sims (95/95 runs).
- Earlier, a unit random tester drove `mc_cache` directly against a shadow memory with random
  delays and the real write-commit timing, across 20+ parameter combinations. It caught two
  bugs the system tests missed (prefetch jobs clearing demand fetch beats, in code since
  removed; an iverilog `@*` with no sensitivity). The tester was in a temporary folder that has
  since been deleted, so it is not part of the submission.
- 2026-12-05, write-buffer ordering bug, found by reading the code and confirmed with a directed
  testbench (`riscvmc_CacheDcache` + `vc_TestDualPortRandDelayMem`, fixed delay 50):
  1. dirty block X is evicted into the write buffer, which drains it beat by beat;
  2. a full-word store to X word 4 misses and re-allocates X without fetching (write-validate);
  3. a few hits make X LRU, and the next miss evicts X while the buffer is still busy, so X's new
     word 4 is written back directly, ahead of the buffer (demand jobs go first);
  4. the buffer then writes X's old beat 1 over it, and a later load of X word 4 returns the old
     value (`0x1004` instead of `0xBEEF`).
  The official tests never hit this. Fixed by not skipping the fetch while the block is still in
  the buffer (`riscvmc-CacheCore.v:372`); the directed test passes and every cycle count is
  unchanged. The testbench was in the scratch folder, not in the repo.

## Rule questions

1. ~~D$ using port 0~~: **answered, not allowed.** Removed (`DUAL 0`).
2. ~~Write-buffer storage~~: **answered on the forum.** Any buffer that temporarily stores data
   counts toward 7 KiB, and so does a register that holds data while the processor continues
   and can answer loads. Our buffer data is in a `vc_RAM` and counted (64 B); its address and
   pending-word mask are registers but hold no data. The outgoing request register `ch_msg`
   holds one 16 B beat while the buffer drains, but never answers a load, so it is not counted
   (counting it would still be only 5,264 B). The refill register `rbuf` is only used while the
   processor waits, which Section 3.5 allows.
3. Course policy on AI-generated code for graded work.

## Not tried yet

- Building the I$ write buffer only when it is used (see Storage).
- A prefetch that fits the rules: 1 block with its address in a single register, stream detection
  so it only fires on sequential misses, and asking the TA whether that is allowed.
- Early restart / hit-under-miss (allowed by the TA; a register that answers loads counts
  toward 7 KiB).
- Using the remaining ~1.9 KiB of budget for unknown private workloads.

## Files

- `lab4/riscvmc/riscvmc-CacheCore.v` — `mc_cache`
- `lab4/riscvmc/riscvmc-CacheIcache.v`, `riscvmc-CacheDcache.v` — the two caches
- `lab4/riscvmc/riscvmc-CacheAll.v` — connects each cache to its own port
- `lab4/riscvmc/riscvmc-CacheMsg.v` — settings
