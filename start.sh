#!/usr/bin/env bash
# Container entrypoint: make sure the weights are on disk, then exec llama-server.
#
# The launch command is exactly the one researched in step 3.4v:
#   llama-server -m <shard 00001-of-00002> --host 0.0.0.0 --port 8080 \
#                --lora <...hermes-adapted-xhigh-LoRA-f16.gguf> --offline ${LLAMA_ARGS}
# The adapter file is converted from the published safetensors by this repo's pipeline
# (models.tsv, step 3.4v): the preview GGUF lacks the mandatory general.type='adapter' key.
# The entrypoint owns -m/--host/--port/--lora/--offline; everything else comes from
# LLAMA_ARGS. -c is deliberately absent: without it n_ctx=0, fit picks the 3x131072 pool,
# and KV q8_0 lands at 5 610 MiB (step 3.4v, checklist item 5).
#
# Environment:
#   MODEL_DIR      root for the weights (default /workspace/models)
#   WEIGHTS_SUBDIR subdirectory produced by models.tsv (default Qwen4-35B-A3B-AD-IQ4_XS-v2)
#   PORT           HTTP port (default 8080)
#   LLAMA_ARGS     extra server flags, see the accepted value in the Dockerfile
#   FETCH_WEIGHTS  1 = download missing files first (default), 0 = assume they are mounted
#   ENABLE_LORA    1 = load the adapter (default), 0 = start without --lora (rollback)
set -euo pipefail

MODEL_DIR="${MODEL_DIR:-/workspace/models}"
WEIGHTS_SUBDIR="${WEIGHTS_SUBDIR:-Qwen4-35B-A3B-AD-IQ4_XS-v2}"
PORT="${PORT:-8080}"
FETCH_WEIGHTS="${FETCH_WEIGHTS:-1}"
ENABLE_LORA="${ENABLE_LORA:-1}"

MODEL_PATH="$MODEL_DIR/$WEIGHTS_SUBDIR/Qwen4-35B-A3B-AD-IQ4_XS-v2-00001-of-00002.gguf"
LORA_PATH="$MODEL_DIR/$WEIGHTS_SUBDIR/Qwen4-35B-A3B-hermes-adapted-xhigh-LoRA-f16.gguf"

if [ "$FETCH_WEIGHTS" = "1" ]; then
    /app/fetch-weights.sh
else
    echo "FETCH_WEIGHTS=0: assuming the weights are already at $MODEL_DIR/$WEIGHTS_SUBDIR"
fi

if [ ! -f "$MODEL_PATH" ]; then
    echo "model file not found: $MODEL_PATH" >&2
    exit 1
fi

lora_args=()
if [ "$ENABLE_LORA" = "1" ]; then
    if [ ! -f "$LORA_PATH" ]; then
        echo "adapter not found: $LORA_PATH (set ENABLE_LORA=0 to start without it)" >&2
        exit 1
    fi
    lora_args=(--lora "$LORA_PATH")
fi

echo "starting llama-server: $MODEL_PATH"
[ "${#lora_args[@]}" -gt 0 ] && echo "  adapter: $LORA_PATH"

# shellcheck disable=SC2086  # LLAMA_ARGS is intentionally word-split
exec /app/llama-server \
    -m "$MODEL_PATH" \
    --host 0.0.0.0 \
    --port "$PORT" \
    "${lora_args[@]}" \
    --offline \
    ${LLAMA_ARGS:-}
