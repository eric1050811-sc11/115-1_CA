# 115-1 CA Lab4 Report

## 1. Introduction

In this lab we add caches between the pipelined RISC-V processor and the backing memory. Part 1 implements the basic I-cache (2 KiB, direct-mapped) and D-cache (4 KiB, 2-way, write-back, write-allocate, LRU), both with 64 B blocks, a 1-cycle read hit and 4 × 128-bit beats per refill or write-back. Part 2 (MyCache) starts from the Part 1 design and tries different associativity, replacement policies, block sizes and the advanced optimizations from the lecture. The final MyCache (4-way true-LRU D-cache with write-validate and a write buffer, each cache on its own memory port) runs `cachestress` in **1,206,355 cycles**, with 5,248 B of the 7 KiB budget.

## 2. Design

### 2.1 Basic I-cache (`riscvbc-CacheBase.v`)

The address is split into tag (21 bits), index (5 bits, 32 sets) and offset (6 bits). There are two `vc_RAM_rst_1w1r_pf`: data (32 × 512 bits) and tag (32 × 23 bits, `{valid, dirty, tag}`), both read combinationally with the index of the latched request, so the tag check and the data are ready in the same cycle. The FSM has 6 states: `IDLE`, `READ_CACHE`, `READ_MEM_REQ`, `READ_MEM_RESP`, `UPDATE_CACHE`, `DONE`.

- Hit (`valid && tag_match`): the word is selected with `read_data[offset*8 +: 32]` and returned in `READ_CACHE`. For back-to-back hits, `memreq_rdy` follows `memresp_rdy` in this state, so the next request is accepted in the same cycle the response leaves, and the FSM stays in `READ_CACHE`.
- Miss: 4 read requests, `refill_addr = block base + refill_counter * 16`. The FSM only moves on after a real handshake (`cachereq_rdy`, then `cacheresp_val`), so it works with random delays. Each beat is shifted in with `refill_data <= {cacheresp_data, refill_data[511:128]}`, so beat 0 ends in the lowest bits. Then `UPDATE_CACHE` writes the block and tag `{1, 0, tag}`, and `DONE` returns the word.

### 2.2 Basic D-cache (`riscvbc-CacheAlt.v`)

Same address split, 32 sets × 2 ways. Each set is one row: data `{way1, way0}` (1024 bits) and tag `{LRU, way1 {v, d, tag}, way0 {v, d, tag}}` (47 bits). With the LRU bit in the same row as both tags, one read gives the hit check and the victim together, and one write updates everything. The LRU bit stores the least recently used way, which is directly the victim: a hit on way 0 sets it to 1, a hit on way 1 sets it to 0, and after a refill it points to the other way.

The FSM adds `WB_MEM_REQ` / `WB_MEM_RESP`:

- Load hit: 1 cycle, as in the I-cache. Store hit: `READ_CACHE → UPDATE_CACHE → DONE`, writing the merged block, the dirty bit and LRU.
- Miss: the victim block and tag are latched (`read_data_vc_reg`, `read_tagS_vc_reg`). If the victim is valid and dirty, its 4 beats are written back first (`wb_addr = {victim tag, index, 6'd0} + wb_counter * 16`, `wb_data = read_data_vc_reg[wb_counter*128 +: 128]`), then the refill runs as in the I-cache. For a store miss the store data is merged into the refilled block and the dirty bit is set.

Since a row holds both ways, every write writes the whole row, and the other way is written with its old value.

### 2.3 MyCache (`riscvmc`)

First I copied the Part 1 caches into `riscvmc`: 16,576,513 cycles, far over the 5M limit. The reason is the benchmark itself: `sensor_a`, `sensor_b` and `output` are 32 KiB each, so `a[i]`, `b[i]` and `out[i]` map to the same set in any cache under 32 KiB, and 2 ways thrash on every access. Also, the memory is not pipelined: each port moves one 16 B beat at a time (~52 cycles), so the cost is mainly **how many beats go through a port**.

Both caches use one parameterized blocking cache module `mc_cache` (ways, sets, block size, replacement and features are parameters) with the Part 1 FSM style (`IDLE / LOOKUP / MEM / UPDATE / DONE`), which made the sweeps in Section 5.2 easy. `mc_cache` is in `riscvmc-CacheCore.v`; `riscvmc_CacheIcache` and `riscvmc_CacheDcache` instantiate it with the parameters from `riscvmc-CacheMsg.v`, and `riscvmc-CacheAll.v` connects the I-cache to port 0 and the D-cache to port 1. Final config: I-cache 1 KiB, 2-way, 8 sets; D-cache 4 KiB, 4-way, 16 sets; both 64 B blocks and LRU. Here are the changes, in the order I added them:

- **4-way, true LRU**: a 2-bit rank per way in the tag row. The accessed way becomes rank 0, and the ways that were more recent move up by one. Victim: an invalid way, otherwise rank 3.
- **1-cycle store hit**: the tag and data rows are written in `LOOKUP`, so store hits are back-to-back like load hits.
- **Write-validate**: a full-word store miss allocates without fetching. The tag row keeps a valid bit per word and a dirty bit per beat (Figure 1). A later load to an invalid word fetches only the missing beats and merges them, and a write-back only writes valid words of dirty beats (using `len` for short runs). This deviates from Section 3.4, where a store miss fetches the whole block first; but on the forum, TA had confirmed that Part 2 may use its own write policy as long as loads return correct data and memory ends up correct.
- **Critical beat first**: a refill requests the beat with the requested word first.
- **Write buffer**: a dirty victim is copied into a 1-block buffer in one cycle and drained in the background. A later miss to that block waits until its writes have completed in memory. Its data is in a `vc_RAM` and counts toward the 7 KiB, as Section 3.5 requires for a write buffer; only its address and pending-word mask (one entry, for the write-back in progress) are registers.

Figure 1 shows one D-cache tag row. All the bookkeeping of a set (tags, valid and dirty bits, LRU ranks) is in this row, so a lookup reads one tag row and one data row, and a hit updates both in the same cycle.

<p align="center"><img src="fig-tagrow.png" alt="D-cache tag row" width="580"></p>

<p align="center"><b>Figure 1: One D-cache tag RAM row (16 rows, one per set)</b></p>

Storage (data only): D 4096 + I 1024 + D write buffer 64 = **5,184 B** used. The I-cache also builds a write buffer that it never writes (64 B, since it never stores), so **5,248 B** are built, ≤ 7,168 B. All data arrays are `vc_RAM`.

## 3. Testing Methodology

**Part 1.** I used the provided assembly tests (43) in all four configurations (`check-asm-riscvbc-{none,icache,dcache,all}`) with both the normal and random-delay simulators. The configurations isolate the bugs: I debugged the I-cache with `icache` first, then the D-cache with `dcache`, then `all`. The random-delay runs matter, because with a fixed delay a FSM that does not wait for `cachereq_rdy` or `cacheresp_val` can still pass by luck. Corner cases the design has to handle: back-to-back hits and a hit while `memresp_rdy` is low; a store hit followed by a load of the same word; sub-word loads and stores; misses with a clean victim, a dirty victim (4-beat write-back, then refill) and store misses; LRU after a hit. All tests and benchmarks pass in all configurations, normal and random delay.

**Part 2.** The same strategy: the 43 assembly tests and the 4 benchmarks with both simulators, plus `cachestress`, which puts 3 streams in one set and so exercises conflict misses, dirty evictions through the write buffer, and store misses without a fetch. MyCache has corner cases that Part 1 does not have, and the design handles each one:

- a block with only some words valid: after full-word stores to words 8–11, a load of word 3 fetches only beats 0, 1 and 3 and keeps beat 2;
- a sub-word store to a word that is not valid fetches first and then merges, while a full-word store skips the fetch;
- a dirty block that is only partly valid writes back only its valid words, in runs that use `len`;
- a miss on a block still in the write buffer, even a full-word store miss, fetches only after the buffer's writes have completed, otherwise old data could win;
- a miss while the write buffer is still busy writes its victim back directly, as in Part 1;
- back-to-back store hits, and a reply held while `memresp_rdy` is low (the same store is written again, which is harmless).

The final design passes `check-asm-riscvmc` and `check-asm-rand-riscvmc` (43/43 each), all 4 benchmarks with both simulators, and `run-cachestress-riscvmc` (95/95 runs).

## 4. Evaluation

**Table 1: Cycle count for each random benchmark (Part 1)**

| benchmark | None | Icache | Dcache | All |
| :-- | --: | --: | --: | --: |
| bin-search-rand | 72,534 | 11,861 | 75,160 | 11,727 |
| cmplx-mult-rand | 187,425 | 90,099 | 169,074 | 20,768 |
| masked-filter-rand | 466,933 | 143,463 | 448,306 | 45,378 |
| vvadd-rand | 73,557 | 37,712 | 68,029 | 11,836 |

**Table 2: Cycles (IPC), normal simulation**

| benchmark | Inst. | None | Icache | Dcache | All |
| :-- | --: | --: | --: | --: | --: |
| bin-search | 1,123 | 69,691 (0.016) | 12,019 (0.093) | 74,790 (0.015) | 11,681 (0.096) |
| cmplx-mult | 2,946 | 165,116 (0.018) | 91,633 (0.032) | 171,875 (0.017) | 21,119 (0.139) |
| masked-filter | 6,961 | 430,870 (0.016) | 143,266 (0.049) | 452,224 (0.015) | 45,563 (0.153) |
| vvadd | 1,061 | 64,748 (0.016) | 37,363 (0.028) | 68,564 (0.015) | 12,532 (0.085) |

**Table 3: Public MyCache result** (`run-cachestress-riscvmc`, PASSED)

| Design | Cycles | Speedup |
| :-- | --: | --: |
| Part 1 copied unchanged | 16,576,513 | 1.0× |
| 4-way LRU D-cache, 1 KiB 2-way I-cache | 1,998,860 | 8.3× |
| + write-validate | 1,442,225 | 11.5× |
| **+ write buffer (final)** | **1,206,355** | **13.7×** |

MyCache vs Part 1 `All` (normal): vvadd 12,532 → 10,837, bin-search 11,681 → 11,571, cmplx-mult 21,119 → 17,480, masked-filter 45,563 → 34,814.

## 5. Discussion

### 5.1 Part 1 configurations

- **None**: every fetch goes to memory, ~60 cycles per instruction (IPC ≈ 0.016) everywhere.
- **Icache**: the biggest single gain (1.7×–5.8×). The loops fit in 2 KiB, so after the compulsory misses almost every fetch hits. What is left is data: bin-search almost reaches `All`, while vvadd and cmplx-mult stay far from it.
- **Dcache**: alone, 4–7% **slower** than None. Without an I-cache the processor already waits ~52 cycles for every fetch, and a data access on the other port overlaps with it, so a hit saves almost nothing, but a miss now takes 4 beats (~210 cycles) where only ~52 overlap.
- **All**: on top of the I-cache, the D-cache gives 3.0× on vvadd, 4.3× on cmplx-mult and 3.1× on masked-filter. These are streaming/stencil accesses: one block serves 16 consecutive words (spatial locality), and masked-filter also reuses neighbouring rows (temporal). bin-search gains only 3%: each probe jumps to a different block, so most of a refill is wasted; only the first levels of the search are reused.
- **Random delay**: only None is clearly slower (+4% to +14%); the other configurations stay within 6% of the normal runs.

### 5.2 MyCache trade-offs

Final rules (each cache on its own port), all with write-validate and the write buffer:

| D-cache variant | Cycles |
| :-- | --: |
| **4-way, 16 sets, 64 B (final)** | **1,206,355** |
| 5-way, 16 sets, 64 B (5 KiB) | 1,203,988 |
| 8-way, 8 sets, 64 B | 1,206,159 |
| 4-way, 32 sets, 32 B | 1,227,927 |
| 4-way, 8 sets, 128 B | 1,238,024 |

An earlier version, in which the D-cache also used port 0, ranked the other choices (893K baseline): 1 or 2 ways >5M; LRU = tree-PLRU 893K, FIFO 968K, random 1.33M; a 512 B direct-mapped I-cache 2.68M.

- **Associativity** matters most: 3 streams plus the correction table need 4 ways, and 1 or 2 ways thrash. More ways give almost nothing (5-way −0.2%, 8-way 0%), since the ~97 KiB working set never fits and the rest are capacity misses.
- **Replacement**: LRU = tree-PLRU with 4 ways. FIFO and random ignore reuse, so they can evict a block still in use, most likely the correction table.
- **Block size**: a bigger block does not make a beat cheaper. 32 B blocks need 2× more misses (+1.8%); 128 B blocks fetch beats that are evicted before use (+2.6%).
- **I-cache**: 512 B is too small for the loop; 1 KiB 2-way is enough, and the rest of the budget is better spent on the D-side.
- **Write-validate (−28%)**: the init loop and the kernel overwrite whole blocks, so fetching them on a store miss is wasted.
- **Write buffer (−16%)**: the dirty victim is written after the refill instead of before it, so it leaves the miss's critical path.
- **Not used**: sending D-cache requests through the I-cache's idle port would almost double D-cache bandwidth (−38% in the earlier version), but the TA ruled that each cache must use only its own port.

Since the private tests may differ, nothing is specific to the public benchmark. The remaining ~1.9 KiB could become a 5th way for workloads with more streams.
