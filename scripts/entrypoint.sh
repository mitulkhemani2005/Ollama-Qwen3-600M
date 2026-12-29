#!/bin/sh
set -eu

model=${INFERENCE_MODEL:?Missing INFERENCE_MODEL}
ready=/run/ollama-ready
warmup=/run/ollama-warmup.log
server_pid=
task_pid=

cleanup() {
    rm -f "$ready" "$warmup"
    for pid in "$task_pid" "$server_pid"; do
        if [ -n "$pid" ]; then
            kill -TERM "$pid" 2>/dev/null || true
        fi
    done
    for pid in "$task_pid" "$server_pid"; do
        if [ -n "$pid" ]; then
            wait "$pid" 2>/dev/null || true
        fi
    done
}

fail() {
    status=${2:-1}
    if [ "$status" -eq 42 ]; then
        printf '[ollama-init] GPU startup error: %s\n' "$1" >&2
    else
        printf '[ollama-init] Startup error: %s\n' "$1" >&2
    fi
    exit "$status"
}

run_client() {
    OLLAMA_HOST=http://127.0.0.1:11434 "$@" &
    task_pid=$!
    result=0
    wait "$task_pid" || result=$?
    task_pid=
    return "$result"
}

trap cleanup EXIT
trap 'exit 0' INT TERM
rm -f "$ready"

# A reserved exit status lets the host distinguish a GPU failure from a pull,
# volume, startup timeout, or other application error.
if [ "$INFERENCE_DEVICE" = gpu ]; then
    if ! run_client timeout 15 nvidia-smi -L; then
        fail 'NVIDIA devices are unavailable inside the container.' 42
    fi
    if ! mkdir -p "${CUDA_CACHE_PATH:?Missing CUDA_CACHE_PATH}"; then
        fail "Cannot create the CUDA cache directory: $CUDA_CACHE_PATH"
    fi
fi

ollama serve &
server_pid=$!
attempts=0
until OLLAMA_HOST=http://127.0.0.1:11434 timeout 2 ollama list >/dev/null 2>&1; do
    attempts=$((attempts + 1))
    kill -0 "$server_pid" 2>/dev/null || fail 'Ollama exited before becoming ready.'
    [ "$attempts" -lt 30 ] || fail 'Timed out waiting for the local Ollama API.'
    sleep 1
done

if details=$(OLLAMA_HOST=http://127.0.0.1:11434 timeout 15 ollama show -- "$model" 2>&1); then
    printf '[ollama-init] Using cached model %s.\n' "$model"
else
    case "$details" in
        "Error: model "*"not found"*) ;;
        *) fail "Unable to inspect model $model: $details" ;;
    esac
    printf '[ollama-init] Downloading model %s.\n' "$model"
    run_client ollama pull -- "$model" || fail "Model download failed: $model"
fi

if [ "$INFERENCE_DEVICE" = gpu ]; then
    if ! run_client timeout 300 ollama run --keepalive 2m -- "$model" \
        'Reply with just the word OK. /no_think' </dev/null >"$warmup" 2>&1; then
        cat "$warmup" >&2
        if grep -Eiq 'CUDA error|CUDA out of memory|failed to initialize CUDA|no CUDA-capable device|NVML error' "$warmup" ||
            ! run_client timeout 15 nvidia-smi -L >/dev/null 2>&1; then
            fail 'NVIDIA initialization failed during inference.' 42
        fi
        fail "Model warm-up failed: $model"
    fi
    rm -f "$warmup"

    # Ollama displays standard registry names in short form and includes the tag.
    display_name=${model#registry.ollama.ai/}
    display_name=${display_name#library/}
    case "${display_name##*/}" in
        *:*) ;;
        *) display_name="$display_name:latest" ;;
    esac
    loaded=$(OLLAMA_HOST=http://127.0.0.1:11434 timeout 10 ollama ps) ||
        fail 'Could not inspect the loaded model.'
    processor=$(printf '%s\n' "$loaded" | awk -v model="$display_name" '
        $1 == model {
            for (i = 3; i < NF; i++) {
                if ($i ~ /%$/ && $(i + 1) ~ /^(CPU|GPU|CPU\/GPU)$/) {
                    print $i, $(i + 1)
                    found = 1
                    exit
                }
            }
        }
        END { if (!found) exit 1 }
    ') ||
        fail "Could not identify $display_name in ollama ps."
    case "$processor" in
        *GPU) ;;
        '100% CPU') fail "Ollama loaded $model entirely on CPU." 42 ;;
        *) fail "Unexpected processor reported by ollama ps: $processor" ;;
    esac
    printf '[ollama-init] GPU warm-up succeeded (%s).\n' "$processor"
fi

touch "$ready"
printf '[ollama-init] Ready to serve %s.\n' "$model"
wait "$server_pid" || fail 'Ollama server stopped unexpectedly.'
fail 'Ollama server stopped unexpectedly.'
