# Seppia + Qwen4-35B-A3B: 1M-context tuning and runtime changes

**Date:** 2026-12-14
**Scope:** Two production inference nodes running `Qwen4-35B-A3B` with Seppia and DFlash2.
**Privacy:** All hostnames, IP addresses, container identifiers, usernames, credentials, tokens and internal URLs have been removed. Hardware specifications and model names are retained because they are required to interpret the measurements.

## 1. Summary

Two nodes were tuned and validated for long-context (1M-token) production use with `Qwen4-35B-A3B` (UD-IQ4_XS, including SC117 abliterated weights) and Seppia's `seal2` KV format. Both nodes use the same runtime settings: 1M context, `--kv-grow on`, `--embed-host on`, DFlash2 speculative decoding, vision support, a 2K-token minimum for disk parking, and 8 GiB host KV budget.

| Node | Hardware | GPU | Context | Result |
|---|---|---:|---:|---|
| A | 7950X, 128 GiB RAM | RTX PRO 4000 24 GiB | 1,048,576 | 1M TTFT 187.979 s; 50/50 soak requests passed; 186.296 s after MTP-head update |
| B | 285HX, 96 GiB RAM, 2x L4 23 GiB | L4 x16 (GPU0) | 1,048,576 | 1M TTFT 366.879 s; 2.71x faster than the previous Strata runtime |

Production conclusion for both nodes:

- `seal2` is the production KV format. `seal3` was measured and rejected for this workload.
- `DFlash2` is used for 1M decoding. Seppia native MTP is capped at 32K context and is not usable at 1M.
- Node A needs 96 GiB container memory for the 50-session 1M soak; Node B needs 64 GiB for single-session 1M.
- Both nodes use the Qwen4 thinking-mode sampling parameters from the model card: `temperature=1.0`, `top_p=0.95`, `top_k=20`, `min_p=0`, with Hermes configured to send `reasoning_effort=xhigh` as the default.
- Added runtime changes: session-scoped KV entries, background disk parking for sealed KV, and an optional PLE I/O override. They are documented in section 6.

## 2. Runtime baseline and build

Seppia v0.6.4 was compared with a build from `main` at `15e2794` (after PR #146). The main build includes fixes that are not all present in v0.6.4, most importantly the turn-boundary parking work from #118 and the performance changes from #146. Upstream main had already moved on to `80587d0` by 2026-12-14 (notably #180 PLE cache/O_DIRECT work and #182 DFlash2 codebook placement); the measurements below are from the `15e2794`-based branch unless stated otherwise. `--version` still reports `v0.6.4`; tested binaries must therefore be identified by commit and SHA-256.

| Item | Value |
|---|---|
| Upstream | Seppia `main` at `15e2794` (includes #146), plus local changes below |
| Node A build | `sm120`, CUDA 12.x target, 157,093,064 bytes, SHA-256 `bb04d687...4f35` for the unmodified main build |
| Node A production binary | Includes scope + background parking; SHA-256 `8daf16a6...1d5b7f` |
| Node B production binary | `sm89` build of the same branch; 138 MiB, SHA-256 `78eb446b...0835f` |
| Model | `Qwen4-35B-A3B`, UD-IQ4_XS; main weights about 32 GiB plus DFlash2 754 MiB |
| Runtime flags | `seal2`, 1M, `--kv-grow on`, `--embed-host on`, `--vision`, DFlash2, `--min-park-tokens 2048` |
| Sampling defaults | Thinking mode from model card: `temperature 1.0`, `top_p 0.95`, `top_k 20`, `min_p 0` |

Node A's original v0.6.4 smoke test gave 2K TTFT 0.228 s (267 tok/s), 32K 4.586 s (6,795 tok/s), 128K 25.566 s (4,956 tok/s), 512K 81.526 s (6,270 tok/s), and loaded 1M in 19.2 s.

## 3. Performance and KV-format results

### 3.1 Main #146 with seal2

| Context | TTFT | Prefill tok/s | Decode tok/s |
|---|---:|---:|---:|
| 2K (warm) | 0.245 s | 8,327 | 295.1 |
| 32K | 4.563 s | 6,827 | 194.0 |
| 128K | 16.745 s | 7,566 | 232.6 |
| 512K | 79.746 s | 6,410 | 200.3 |
| 1M | 187.979 s | 5,320 | 257.1 |

At 1M the process used 23,544 of 24,467 MiB VRAM and 38.1 GiB RSS. After reducing the root filesystem and moving the model into the root filesystem, 1M TTFT was 186.433-186.499 s; after the new MTP head was applied it was 186.296 s. The differences are within run-to-run noise.

### 3.2 seal2 versus seal3

Qwen4 has 10 full-attention layers, 2 KV heads, head dimension 256, so K+V is 10,240 values per token. With 1M tokens:

| KV format | Bits | Disk per 1M session | 1M result |
|---|---:|---:|---|
| `seal2` | 2-bit K/V | 3.3-3.4 GiB | 187.5-188.0 s; decode 243-257 tok/s |
| `seal3` | 3-bit K/V | 4.68 GiB | 191.5-193.7 s; decode 181-199 tok/s |

`seal3` was 20-23% slower in decoding and 42% larger on disk. `tq3` maps to `seal3` in the Qwen4 KV-format resolver, so it is not a separate production option. **Decision: lock production to `seal2`.**

Reference KL/top-1 values from the SealKV documentation for a different model are 0.004645/97.06% for seal2 and 0.002047/97.06% for seal3; these are not GGUF Q2/Q3 and were used only as background, not as a Qwen4 quality claim.

### 3.3 Tuning matrix

The following were tested at 128K/1M and showed no material gain over the baseline: prefill chunk size, `--vram-budget`, disabling `--kv-grow`, `--min-confidence`, and dense-layer quantization changes. The selected production profile remains: `seal2`, automatic prefill chunk, `--vram-budget 21gb` on Node A (`20gb` on Node B), `--kv-grow on`, `--min-confidence 0.8`, dense weights at the model's existing quantization.

### 3.4 Parking and cache-return results

The baseline parking behavior on a 1M session was:

| Request | Prompt tokens | Cached | Prefilled | TTFT |
|---|---:|---:|---:|---:|
| 128K A -> B -> A | 128K | 126,701 | 66 | 0.097 s |
| 1M A -> B -> A | 1,000,035 | 1,000,035 | 67 | 0.385 s |
| 1M return0 | 1,000,068 | 1,000,037 | 31 | 0.854 s |

A 1M disk entry is about 3.3 GiB. Page-cache hits returned in about 0.57 s; a cold disk hit on the SATA root device returned in about 13.8 s. Moving the root filesystem to NVMe is expected to make the cold return path faster, but was not required for steady-state 1M performance.

## 4. Parking and session-scope work

### 4.1 Why the original parking path was incomplete

The `seal2` KV path uses sealed storage and reports `supports_async_park() == false`. In the original async path, a 1M checkpoint could be queued for disk parking but the write did not complete; only the final scope-switch path synchronously persisted a large entry. A temporary `SEPPIA_PARK_SYNC=1` fallback made parking work, but added 6-9 seconds to each turn and was **rejected for production**.

The replacement design follows three tiers: VRAM for active work, host memory for hot snapshots, and disk for cold checkpoints. Each turn marks a checkpoint dirty and copies a compact snapshot to a host buffer. One background worker drains the queue and writes the sealed bytes. The allocation path waits for eviction only when it needs space; the generation path does not block on a disk write. This is commit `7551b64`.

### 4.2 Session scope

The upstream prefix cache is content-addressed by token prefix hash and had no session identity. Two different sessions with the same prefix could therefore share or overwrite parked entries. The local patch adds:

- `Entry.scope` and `find_prefix(..., scope)` in the tier index.
- Scope in the disk path and in parked-entry lookup.
- `scope` on `Prompt`, `Job`, and `ChatRequest`.
- An optional `X-Seppia-Session` header hashed with FNV-1a 64-bit (offset `1469598103934665603`, prime `1099511628211`, zero mapped to 1).
- Log lines for `session scope=...`, `find scope=...`, `disk find scope=...`, and `park scope=...`.

The patch is commit `9c9d0c7`.

### 4.3 3 x 1M same-prefix validation

Three scopes (alpha/beta/gamma) received the same 1M-token prompt. All initial requests were uncached; after restart, each scope hit its own disk entry and no scope hit another scope's entry:

| Request | Cached | Prefilled | TTFT |
|---|---:|---:|---:|
| A1 alpha | 0 | 1,000,040 | 197.194 s |
| B1 beta | 0 | 1,000,040 | 188.809 s |
| C1 gamma | 0 | 1,000,040 | 188.924 s |
| A2 alpha, after restart | 1,000,035 | 33 | 8.924 s |
| B2 beta, after restart | 1,000,035 | 33 | 0.567 s (page cache) |
| C2 gamma, after restart | 1,000,035 | 33 | 13.817 s (cold disk) |

Disk usage was 14 GiB for the four parked entries (A1 plus three same-token, different-scope entries). There was no overwrite and no cross-scope hit.

### 4.4 50 x 1M soak

Node A completed 50 of 50 1M sessions with 0 failures. TTFT ranged from 187.367 s to 194.177 s (mean 188.386 s). The 51st return-to-zero request returned with `cached=1,000,037`, `prefilled_est=31`, and TTFT 6.760 s. KV disk usage reached about 163 GiB for the 50 entries. Container cgroup peak was 95.52 GiB of 96 GiB, with zero OOM events. All test KV was cleared afterward.

## 5. Memory analysis, PLE, and MoE host copy

### 5.1 Where the 96 GiB goes

During steady state on Node A:

| Component | Size |
|---|---:|
| Model files | 32 GiB |
| PLE pinned host | 10.73 GiB |
| MoE host pinned reserve | 16.70 GiB |
| MoE VRAM (256/256 experts, 40 layers) | 16.25 GiB |
| KV host budget | 8 GiB |
| Anonymous memory | 39.58 GiB |
| File/page cache | 49.83 GiB (about 49.4 GiB inactive) |
| Kernel | 1.4 GiB |

The 96 GiB limit is tight for 50 x 1M: peak was 95.52 GiB. Reducing to 64 GiB or 48 GiB would force page-cache reclaim and leave no margin for the 50-session workload. Node A must keep 96 GiB.

### 5.2 MoE host reserve A/B

All 256 experts were resident in VRAM, yet Seppia kept a 16.70 GiB pinned host copy as an eviction reserve. With `--moe-host-mb off`:

| Setting | 128K cold | 128K warm | 1M | Anonymous memory |
|---|---:|---:|---:|---:|
| Baseline (PLE ram, MoE auto) | 16.7 s | about 16.7 s | 186.5 s | 39.7 GiB |
| `--moe-host-mb off` | 23.524 s | 15.197 s | 186.986 s | 21.8 GiB |

`--moe-host-mb off` saved about 17.9 GiB of anonymous memory and did not slow 1M, but added about 7 s to the first cold 128K request. It was kept as an opt-in experiment and was not made the default in production.

### 5.3 PLE I/O modes

Seppia's PLE path normally pins PLE weights in host memory and uses UVA zero-copy GPU gather (`io=ram`). On the `15e2794` base used for these measurements, a local environment switch, `SEPPIA_PLE_IO=auto|ram|mmap|direct`, was added in commit `2618c24`. Upstream main now has the official `--ple-io` flag and `--ple-cache` from #180/#181 (and #182 for DFlash2 codebooks); those newer features were not in the measured build and must be retested before choosing a production mode:

- `ram`: production; UVA pinned PLE.
- `mmap`: force mmap-backed PLE instead of UVA pin.
- `direct`: bypass page cache for PLE reads.

On the SATA test device:

| PLE mode | 128K TTFT | 1M TTFT | Anonymous memory |
|---|---:|---:|---:|
| ram (production) | 16.7 s | 186.5 s | 39.7 GiB |
| mmap | 21.719 s | 188.610 s | 27.7 GiB |
| direct | 84.157 s | 716.712 s | 27.8 GiB |

`mmap` was only about 1.1% slower at 1M and saved about 12 GiB of anonymous memory; `direct` on SATA was 3.84-5.0x slower because each generated token needs random PLE gathers. The NVMe retest is still pending; `direct` is not a production recommendation until measured on NVMe. PLE is not the KV disk storage: PLE is the per-token embedding gather, while the KV disk is `/opt/seppia-kv`.

## 6. MTP and DFlash2

The Qwen4 model card was updated on 2026-12-07 to replace the MTP head while leaving the main weights unchanged. The SC117 abliterated quantized model was patched in place: shard1 changed from SHA-256 `ba74a00b...c0b50e` to `7cfc30e5...acdf317f`; the patch file was 593,886,776 bytes, SHA-256 `3d8f427a...f41d9b13`. The dry-run, write and verification steps all passed.

Seppia's native MTP path has a hard 32K context cap (`k_mtp_max_ctx_tokens = 32768` in `src/models/qwen4/mtp.h`, enforced in `mtp.cpp`). It therefore cannot be used for the 1M production profile. DFlash2 remains the long-context drafter. A previous comparison on the same model showed native MTP with an older abliterated model at about 153 tok/s decode and accept 0.02, versus DFlash2 at about 309 tok/s and accept 1.95 at 221K; the MTP-head update does not change that 1M decision.

Node B was switched to the same SC117 abliterated weights with the 2026-12-07 MTP head. Node B's 1M TTFT remained 366.879 s, consistent with the official-weight measurement; DFlash2 remains responsible for 1M speculative decoding.

## 7. Node B alignment and GPU comparison

Node B previously ran Strata 0.2.29 with an NVFP4 engine. Its root filesystem was cleaned, external data mounts were removed, memory was raised from 24 GiB to 64 GiB, and Seppia was built for `sm89` with CUDA 13.1. The old Strata service was disabled and its files removed; the official Qwen4 directory was retained only as a rollback copy.

GPU comparison at 1M:

| GPU | Link | 1M TTFT | Prefill tok/s | Decode tok/s | 128K TTFT |
|---|---|---:|---:|---:|---:|
| L4 GPU1 | x4 | 445.303 s | 2,246 | 69.9 | 29.037 s |
| L4 GPU0 | x16 | 369.163 s | 2,710 | 84.7 | 28.360 s |

GPU0 was 17.1% faster at 1M and was fixed as the production GPU. The production numbers after switching to SC117 abliterated were 2K 0.703 s, 128K 28.246 s, and 1M 366.879 s. Compared with the previous Strata 1M result (999.4 s), Seppia is 2.71x faster; 128K improved from 49.26 s to 28.36 s (1.74x), while decode throughput was similar (84.7 vs 83.1 tok/s).

## 8. Code changes and upstream recommendations

The local branch is based on upstream `15e2794` and contains 16 changed files (+290/-40 lines) across four commits. Suggested upstream work, in priority order:

1. **Session-scoped KV entries (commit `9c9d0c7`)** — Add an optional scope/session key to parked and cached KV entries (`X-Seppia-Session` or equivalent request field), include it in prefix lookup and disk paths, and make the default behavior explicit. Without this, equal token prefixes from different sessions can share or overwrite parked entries. Include the FNV-1a 64-bit key, zero-to-one mapping, and the three-scope test in the upstream test suite. This is both a correctness and multi-tenant isolation issue.
2. **Background disk parking for sealed KV (commit `7551b64`)** — `seal2` reports `supports_async_park() == false`; the original async path did not complete a 1M disk park. Add a dirty-checkpoint snapshot queue and a single background writer, wait only on allocation pressure, and expose metrics for queue depth, bytes parked, and wait time. Avoid a synchronous per-turn write: the measured sync fallback added 6-9 s per turn and was rejected.
3. **PLE I/O policy (local commit `2618c24`; upstream now has `--ple-io`/`--ple-cache`, #180/#181)** — No need to upstream the local env-only patch. Re-test the official `--ple-io ram|mmap|direct` and `--ple-cache` modes on current main. In our measurements `mmap` kept 1M TTFT within about 1.1% while saving about 12 GiB anonymous memory; `direct` must be documented as NVMe-only and must not be used on SATA (3.84-5.0x slowdown). Keep the effective PLE mode visible in startup logs/health.
4. **MoE host reserve policy** — All 256 experts fit in VRAM, but an unconditional 16.7 GiB pinned host reserve remains. Add an automatic policy or clear flag to disable the reserve when all experts are resident. On Node A this saved 17.9 GiB but cost about 7 s on the first cold 128K request; document that trade-off and report reserve usage in `/metrics`.
5. **MTP/DFlash2 guardrails (cf. #102/#110/#91)** — The 32K cap still exists; warn or fail clearly when `--drafter mtp` is requested above it, keep DFlash2 documented as the long-context path, and add the limit to `--help` and startup diagnostics. A future MTP or DMTP path without the 32K cap would be a separate feature request.
6. **Build metadata** — `--version` reports `v0.6.4` even for a main/#146 build. Embed the git commit and dirty state in `--version`, `/health`, and logs; this is necessary for reproducible support and issue reports.
7. **Seal2 parking behavior** — Either implement async parking for sealed KV or make `supports_async_park()` and the fallback behavior visible in metrics/logs. The current silent gap is easy to misdiagnose as a disk-budget issue.
8. **Tuning defaults** — The measured matrix did not find gains from changing prefill chunk, `--vram-budget`, `kv-grow`, `--min-confidence`, or dense quantization. Keep the defaults documented above; publish the matrix so users do not spend time on the same dead ends.

## 9. Production checklist

- [x] `seal2` locked; `seal3`/`tq3` disabled for production.
- [x] 1M context, DFlash2, vision, `--kv-grow on`, `--min-park-tokens 2048`.
- [x] Session-scoped KV with background disk parking; 3 x 1M isolation test passed.
- [x] 50 x 1M soak passed with 0 failures; KV cleared afterward.
- [x] Node A: 96 GiB container memory; 240 GiB root filesystem; model in root filesystem.
- [x] Node B: 64 GiB container memory; GPU0 x16 fixed; Strata disabled.
- [x] Both nodes on SC117 abliterated model with 2026-12-07 MTP head.
- [x] Hermes entries for both nodes: default `reasoning_effort=xhigh`, thinking sampling `temperature 1.0 / top_p 0.95 / top_k 20 / min_p 0`.
- [ ] NVMe retest for PLE `direct` and cold KV return path (deferred).
- [ ] Upstream issue/PR for the changes in section 8 (this report accompanies the upstream issue).

## 10. Reproduction pattern

The sanitized launch shape is:

```text
seppia serve <model-dir> \
  --host 0.0.0.0 --port 8080 --model-id qwen4-35b-a3b \
  --ctx-size 1048576 --kv-format seal2 --kv-grow on \
  --drafter dflash2 --drafter-path <dflash2-dir> \
  --embed-host on --vision \
  --vram-budget 21gb --kv-host-budget 8gb \
  --kv-disk <kv-dir> --kv-disk-budget 175gb \
  --min-park-tokens 2048
```

Use `--vram-budget 20gb` on the L4 node. The exact model paths and local service unit are deployment-specific and intentionally omitted here.
