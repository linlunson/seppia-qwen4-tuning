# [Feature/Perf] Qwen4 1M production notes: session-scoped KV, background sealed parking, and host-reserve policy

## Summary

We tuned two `Qwen4-35B-A3B` (UD-IQ4_XS, including SC117 abliterated) deployments for 1M-token production use on Seppia (`main` at `15e2794`, after #146). We validated a 50 x 1M soak with 0 failures and 95.52 GiB / 96 GiB peak on the 24 GiB-GPU node, and 1M TTFT 366.879 s on a dual-L4 node (GPU0 x16).

Three issues were found while making long-context parking reliable:

1. **KV cache entries are content-addressed by token prefix only.** Two different sessions with the same prefix can share or overwrite parked entries. We implemented an optional session scope and verified three scopes with the same 1M-token prefix cannot collide.
2. **Sealed KV (`seal2`) has no asynchronous disk-parking path.** A per-turn synchronous park made `SEPPIA_PARK_SYNC=1` add 6-9 s per turn, which is unacceptable. We implemented a dirty-checkpoint snapshot plus a single background disk writer, waiting only under allocation pressure.
3. **MoE host reserve is allocated even when all 256 experts are already resident in VRAM.** Disabling it (`--moe-host-mb off`) saved 17.9 GiB anonymous memory with no 1M regression, but added about 7 s to the first cold 128K request.

This report also includes the tuning matrix, seal2 vs seal3 results, PLE measurements, MTP/DFlash2 findings, and an implementation/benchmark artifact link. The full sanitized report and patch series are at **https://github.com/linlunson/seppia-qwen4-tuning** (mirrored to a private Forgejo instance).

## Environment

- Seppia: `main` at `15e2794` (`--version` still reports `v0.6.4`), plus local commits below; upstream main had moved to `80587d0` by the time of writing (#180/#181 PLE cache/O_DIRECT and #182 DFlash2 codebooks were not in the measured build).
- Node A: 7950X, 128 GiB RAM, RTX PRO 4000 24 GiB, SATA root SSD; container limit 96 GiB.
- Node B: 285HX, 96 GiB RAM, 2 x L4 23 GiB; GPU0 x16; container limit 64 GiB.
- Model: `Qwen4-35B-A3B` UD-IQ4_XS (SC117 abliterated shard1 `7cfc30e5...` with 2026-12-07 MTP head), DFlash2 754 MiB, vision enabled.
- Production flags (Node A): `--ctx 1048576 --kv-grow on --quant kv=seal2 --embed-host on --vision --drafter dflash2 --vram-budget 21gb --kv-host-budget 8gb --kv-disk <dir> --kv-disk-budget 175gb --min-park-tokens 2048`; Node B uses `--vram-budget 20gb`.
- Sampling: Qwen4 thinking-mode defaults, `temperature=1.0`, `top_p=0.95`, `top_k=20`, `min_p=0`.

## Evidence

### 1M performance (Node A, seal2)

| Context | TTFT | Prefill tok/s | Decode tok/s |
|---|---:|---:|---:|
| 2K warm | 0.245 s | 8,327 | 295.1 |
| 32K | 4.563 s | 6,827 | 194.0 |
| 128K | 16.745 s | 7,566 | 232.6 |
| 512K | 79.746 s | 6,410 | 200.3 |
| 1M | 187.979 s | 5,320 | 257.1 |

- 50 x 1M soak: 50/50 passed, 0 failures; TTFT 187.367-194.177 s, mean 188.386 s; KV disk about 163 GiB; cgroup peak 95.52 GiB / 96 GiB; 0 OOM events; return-to-zero request cached 1,000,037 tokens and returned in 6.760 s.
- `seal3`: 1M 191.5-193.7 s, decode 181-199 tok/s, disk 4.68 GiB vs 3.3-3.4 GiB; 20-23% slower decode and 42% larger. `tq3` maps to `seal3`; production locked to `seal2`.
- Tuning matrix: prefill chunk, `--vram-budget`, `kv-grow`, `--min-confidence`, and dense quantization changes gave no material gain over the baseline above.
- Node B: 1M 366.879 s with SC117 abliterated; GPU1 x4 was 445.303 s vs GPU0 x16 369.163 s (-17.1%). Strata baseline was 999.4 s (2.71x).

### Session scope validation

Three scopes with identical 1M-token prompts all initially missed (`cached=0`, about 188-197 s TTFT). After a service restart, each scope restored only its own entry (`cached=1,000,035`, `prefilled=33`): alpha 8.924 s, beta 0.567 s (page cache), gamma 13.817 s (cold disk). Disk usage 14 GiB; no overwrite and no cross-scope hit.

### Parking/latency validation

- 128K A -> B -> A: `cached=126,701`, `prefilled=66`, TTFT 0.097 s.
- 1M A -> B -> A: `cached=1,000,035`, `prefilled=67`, TTFT 0.385 s.
- 1M return-to-zero: `cached=1,000,037`, TTFT 0.854 s.
- Cold SATA read of a 3.3 GiB 1M entry: about 13.8 s; page-cache hit: about 0.57 s.

### MoE / PLE measurements

| Configuration | 128K cold | 128K warm | 1M | Anonymous memory |
|---|---:|---:|---:|---:|
| Baseline (MoE auto, PLE ram) | 16.7 s | ~16.7 s | 186.5 s | 39.7 GiB |
| `--moe-host-mb off` | 23.524 s | 15.197 s | 186.986 s | 21.8 GiB |
| `SEPPIA_PLE_IO=mmap` (local switch) | 21.719 s | — | 188.610 s | 27.7 GiB |
| `SEPPIA_PLE_IO=direct` on SATA (local switch) | 84.157 s | — | 716.712 s | 27.8 GiB |

The PLE numbers are from the `15e2794` base; upstream #180/#181 already adds `--ple-io` and `--ple-cache`, and #182 changes DFlash2 codebook placement. These should be retested on current main before production selection. `direct` is not suitable for SATA; `mmap` was within about 1.1% at 1M in this test.

### MTP

Native MTP still has `k_mtp_max_ctx_tokens = 32768` in `src/models/qwen4/mtp.h`; DFlash2 is required for 1M. The Qwen4 model card's 2026-12-07 MTP-head update was applied to the SC117 shard1 (`ba74a00b...` -> `7cfc30e5...`); it does not change the 1M DFlash2 decision.

## Proposed changes

### A. Session-scoped KV entries (correctness / multi-tenant isolation)

- Add an optional scope/session key to `tier::Entry` and include it in `find_prefix`, disk paths, and parked-entry metadata. Accept `X-Seppia-Session` or an equivalent request field; define behavior when absent (e.g. a shared/default scope for compatibility).
- Hash the session key to 64-bit (our implementation uses FNV-1a 64-bit with zero mapped to 1) and log the scope in `session`, `find`, `disk find`, and `park` messages.
- Add a test with two/three sessions sharing the same 1M prefix and verify distinct disk entries and no cross-scope hits. Our local commit `9c9d0c7` is in the linked patch series.

### B. Background disk parking for sealed KV (avoid per-turn sync writes)

- Current `Session::park_checkpoint` calls `store_->park()` synchronously. For sealed `seal2` KV, a 1M checkpoint is about 3.3 GiB; making this per-turn would add 6-9 s per turn (measured with a temporary sync fallback, rejected).
- Add a dirty-checkpoint snapshot queue with one background worker:
  - turn path snapshots the checkpoint to a host buffer and marks it dirty; no disk write on the turn path;
  - worker drains the queue and writes sealed bytes to disk; coalesce multiple updates per checkpoint;
  - allocation/eviction path waits for pending parking only when capacity is needed, not on the normal generation path.
- Expose queue depth, bytes parked, worker wait time, and failure/retry counts in `/metrics`; our local commit `7551b64` is a working prototype.
- This is separate from #153 (mid-decode async park stalled DFlash2 and was removed in #163); the proposal is a dedicated turn-boundary background writer, not mid-decode async execution.

### C. MoE host reserve policy

- Add an automatic policy (or make the default clear) to avoid allocating a pinned host reserve when the planner already has all experts resident in VRAM. `--moe-host-mb off` exists and should be reported by `/health`/`/metrics`.
- Document the trade-off measured here: 17.9 GiB anon memory saved, 1M unchanged, first cold 128K +7 s.

### D. MTP guardrails and documentation

- Warn or fail clearly when `--drafter mtp` is used above the 32K cap; add the cap to `--help` and startup diagnostics. Keep DFlash2 as the documented 1M drafter. Related: #102, #110, #91.

### E. Build metadata

- `--version` reports `v0.6.4` even for a `main` build at `15e2794`. Embed git commit (and dirty state) in `--version`, `/health`, and startup logs so performance reports and issues are reproducible. This directly affected our ability to state which code produced the numbers.

### F. PLE / tuning documentation

- Upstream #180/#181 already provides `--ple-io` and `--ple-cache`; we recommend documenting `ram`/`mmap`/`direct` trade-offs and the NVMe-only nature of `direct`, and publishing the tuning matrix (seal2 vs seal3, no gain from chunk/VRAM-budget/min-confidence changes) in `docs/`.
- No new code request for PLE I/O from this report; the local env switch `2618c24` is superseded by upstream flags.

## Related issues/PRs

#118 (turn-boundary reuse), #123 (disk KV promotion), #153/#163 (async park stall), #110/#102 (MTP window / restore protection), #180/#181 (PLE cache/CLI docs), #182 (DFlash2 codebooks), #134/#89 (PLE I/O).

## Artifacts

- Sanitized report, benchmark CSV, launch example, and four-patch series: https://github.com/linlunson/seppia-qwen4-tuning
- Local branch base: `15e2794`; production commits: `9c9d0c7`, `7551b64`, `2618c24`. The `9048683` sync fallback is included only as a rejected historical patch.
- No hostnames, IP addresses, usernames, credentials, tokens, or internal URLs are included.

## Checklist

- [x] Reproduced on two hardware classes (24 GiB GPU and dual L4).
- [x] 50 x 1M soak passed with 0 OOM.
- [x] Three-scope isolation validated across restart.
- [x] Per-turn sync parking measured and rejected.
- [ ] Upstream test coverage for scope and background parking.
