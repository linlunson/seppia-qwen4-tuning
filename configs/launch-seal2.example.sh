#!/usr/bin/env bash
# Example Seppia seal2 launch profile (no credentials, no private host data).
set -euo pipefail

SEPPIA_BIN=${SEPPIA_BIN:-/opt/seppia/bin/seppia}
MODEL=${MODEL:-/opt/models/qwen4-iq4xs/model-00001-of-00002.gguf}
DRAFTER=${DRAFTER:-/opt/models/qwen4-dflash2}
MMPROJ=${MMPROJ:-/opt/models/qwen4-iq4xs/mmproj-BF16.gguf}
KV_DIR=${KV_DIR:-/opt/seppia-kv}
PORT=${PORT:-8080}
MODEL_ID=${MODEL_ID:-qwen4-35b-a3b}
VRAM_BUDGET=${VRAM_BUDGET:-21gb}
KV_HOST_BUDGET=${KV_HOST_BUDGET:-8gb}
KV_DISK_BUDGET=${KV_DISK_BUDGET:-175gb}

export LD_LIBRARY_PATH=${LD_LIBRARY_PATH:-/opt/seppia/lib:/usr/local/cuda/lib64}
mkdir -p "$KV_DIR"
case "$(findmnt -no FSTYPE -T "$KV_DIR" 2>/dev/null || true)" in
  tmpfs) echo "refusing tmpfs for --kv-disk"; exit 1;;
esac

exec "$SEPPIA_BIN" serve "$MODEL" \
  --ctx 1048576 \
  --kv-grow on \
  --quant kv=seal2 \
  --embed-host on \
  --vision "$MMPROJ" \
  --drafter dflash2 \
  --drafter-path "$DRAFTER" \
  --vram-budget "$VRAM_BUDGET" \
  --kv-host-budget "$KV_HOST_BUDGET" \
  --kv-disk "$KV_DIR" \
  --kv-disk-budget "$KV_DISK_BUDGET" \
  --min-park-tokens 2048 \
  --host 0.0.0.0 \
  --port "$PORT" \
  --model-id "$MODEL_ID"
