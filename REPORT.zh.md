# Qwen4-35B Seppia 调优/改造总结（2026-12-14）

> 公开版英文报告：`qwen4_seppia_tuning_report_20261214.md`（已脱敏：无主机名/IP/容器号/账号/令牌/内部 URL；保留硬件配置）。本文件供 Hermes 知识库与 Obsidian 同步。

## 两台生产节点

| 节点 | 硬件 | GPU | 1M 结果 |
|---|---|---|---:|
| A | 7950X / 128G | RTX PRO 4000 24G | 187.979s；50×1M 50/50；50 槽峰值 95.52G/96G；新 MTP 186.296s |
| B | 285HX / 96G / 2×L4 23G | L4 GPU0 x16 | 366.879s；对比 Strata 999.4s = 2.71× |

- 两者均为**生产力等级**；Hermes 默认 thinking 采样：`temperature=1.0 top_p=0.95 top_k=20 min_p=0` + `reasoning_effort=xhigh`。
- 模型：Qwen4-35B-A3B UD-IQ4_XS（SC117 abliterated，shard1 `7cfc30e5…`，2026-12-07 新 MTP head）；DFlash2 754M；vision。
- 生产 KV：**seal2**、1M、`--kv-grow on`、`--embed-host on`、`--min-park-tokens 2048`、host KV 8G、disk 175G；A `--vram-budget 21gb`、B `20gb`。
- 运行时：Seppia main `15e2794`（#146）+ `9c9d0c7`（scope）+ `7551b64`（后台停车）+ `2618c24`（PLE IO）；A sm120 sha `8daf16a6…`，B sm89 sha `78eb446b…`。

## 关键性能

| Context | A seal2 TTFT | prefill t/s | decode t/s |
|---|---:|---:|---:|
| 2K 热 | 0.245s | 8,327 | 295.1 |
| 32K | 4.563s | 6,827 | 194.0 |
| 128K | 16.745s | 7,566 | 232.6 |
| 512K | 79.746s | 6,410 | 200.3 |
| 1M | 187.979s | 5,320 | 257.1 |

- seal3 对照：1M 191.5–193.7s，decode 181–199，盘 +42%（4.68G）；放弃，锁 seal2。tq3 映射 seal3。
- 调参矩阵（prefill chunk/vram-budget/kv-grow/min-confidence/dense 量化）无实质增益；默认即最优。
- 停车：128K 0.097s、1M 0.385s；1M 盘条目 3.3G；页缓存返回 0.57s，SATA 冷盘 13.8s。
- 50×1M soak：50/50、0 失败；TTFT 187.367–194.177s，平均 188.386s；KV 163G；return0 cached 1,000,037 / 6.760s；OOM 0，已清 KV。

## 代码改造（16 文件 +290/-40）

1. **Session scope**（`9c9d0c7`）：`Entry.scope`、`find_prefix(...,scope)`、磁盘 scope 路径、`Prompt/Job/ChatRequest.scope`；`X-Seppia-Session` FNV-1a 64-bit（offset `1469598103934665603`，prime `1099511628211`，0→1）。3×1M 同前缀 alpha/beta/gamma：重启后各命中自己的 1M，盘 14G，无覆盖/无跨 scope。
2. **后台磁盘停车**（`7551b64`）：seal2 `supports_async_park()==false`，原 async 1M 不落盘；临时 `SEPPIA_PARK_SYNC=1` 每轮 +6–9s 被否。改为每轮 snapshot 到 host + 单 worker 队列 `park_disk_bytes()`，只在分配压力等待；不阻塞生成。
3. **PLE IO**（本地 `2618c24`；上游 main 12-14 已有 `--ple-io`/`--ple-cache`，见 #180/#181，另有 #182）：本地 env patch 不必上游；需用新版复测官方参数。ram 生产；mmap 1M 188.610s（+1.1%）省约 12G anon；direct SATA 128K 84.157s / 1M 716.712s（3.84–5×），NVMe 后再测。
4. **MoE host off A/B**：1M 186.986s 不变，anon 省 17.9G（39.7→21.8G），但首次 128K 冷请求 +7s（23.524 vs 16.7s）；未上生产，待定。
5. **MTP 更新**：Qwen 官方 12-07 更新 MTP head，SC117 shard1 `ba74a00b…`→`7cfc30e5…`；Seppia native MTP 硬上限 32768，1M 仍用 DFlash2。
6. **Node B 对齐**：Strata 0.2.29→Seppia sm89；根盘清理、无外挂、24G→64G；GPU1 x4 445.3s vs GPU0 x16 369.2s（-17.1%），固定 GPU0；128K 28.36s、1M 369.0s；官方目录保留回滚；SC117 abliterated 1M 366.879s。

## 上游建议（给 Seppia issue）

- 加 session scope（安全/多租户隔离，避免同前缀不同会话互相覆盖）。
- 实现 sealed KV 后台停车；暴露 queue/bytes/wait 指标；修 `supports_async_park()==false` 的静默缺口；不要同步每轮写盘。
- 将 PLE IO 模式做成正式参数/环境项；`mmap` 省内存，`direct` 仅 NVMe；启动日志/健康检查显示生效模式。
- MoE 100% VRAM 时自动/可选关闭 host pinned reserve；文档写清 cold 128K 代价（17.9G 换来 +7s）。
- MTP 超 32K 明确 warn/fail；文档写好 DFlash2 长上下文；`--version` 嵌入 git commit/dirty。

## Hermes 模型表

- 丢失的 `节点 B 的 Hermes 条目` 节点与其下 `L_Qwen-35B` 已从备份恢复（2026-12-14），base_url 指向 B，生产验证返回 `节点 B-OK`。
- `节点 A 的 Hermes 条目` 的 `L_Qwen-35B` 指向 A，验证返回 `节点 A-OK`；两者 extra_body 均为模型卡 thinking 采样 + `reasoning_effort=xhigh`。

## 公开/知识库

- 英文完整报告：`REPORT.md`。
- Forgejo/GitHub：见发布仓库 `seppia-qwen4-tuning`；Seppia 上游 issue 使用规范结构（Summary/Environment/Evidence/Proposed changes/References）。
