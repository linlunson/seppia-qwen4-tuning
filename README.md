# Seppia Qwen4-35B-A3B 1M tuning notes

Sanitized technical report and local patch series from tuning two production
`Qwen4-35B-A3B` (UD-IQ4_XS, including SC117 abliterated) deployments on Seppia.

- **Full report (English):** [`REPORT.md`](REPORT.md)
- **中文摘要:** [`REPORT.zh.md`](REPORT.zh.md)
- **Patch series:** [`patches/`](patches/) — based on Seppia `main` at `15e2794` (#146)
- **Example launch config:** [`configs/launch-seal2.example.sh`](configs/launch-seal2.example.sh)
- **Benchmark summary:** [`benchmarks/summary.csv`](benchmarks/summary.csv)
- **Upstream issue draft:** [`ISSUE.md`](ISSUE.md)

## Key results

| Item | Result |
|---|---|
| Small-GPU node (RTX PRO 4000 24G) | 1M TTFT 187.979 s, prefill 5,320 tok/s, decode 257.1 tok/s |
| 50 x 1M soak | 50/50 passed, 0 OOM, peak 95.52 GiB / 96 GiB, average TTFT 188.386 s |
| Dual-L4 node (GPU0 x16) | 1M TTFT 366.879 s (2.71x faster than prior runtime) |
| KV format | `seal2` locked; `seal3` 20-23% slower decode and 42% larger |
| Long-context drafter | DFlash2; Seppia native MTP is capped at 32K context |
| Code changes | 16 files, +290/-40: session scope, background disk parking, PLE I/O override |

## Privacy

All hostnames, IP addresses, container identifiers, usernames, credentials,
tokens and internal URLs have been removed. Hardware specifications and public
model names are retained. The patch series contains source changes only.

## Provenance

Base: Seppia `main` at `15e2794` (includes PR #146). Local commits:

1. `9c9d0c7` — session-scoped KV parking (`0001-...patch`)
2. `9048683` — synchronous park fallback (`0002-...patch`; experimental, **not** production)
3. `7551b64` — background disk checkpoint parking (`0003-...patch`; production)
4. `2618c24` — optional `SEPPIA_PLE_IO` override (`0004-...patch`)

The production build uses `9c9d0c7`, `7551b64`, and `2618c24`; the synchronous
`9048683` path was measured at +6-9 s per turn and rejected. Keep it only as a
historical/fallback reference.
