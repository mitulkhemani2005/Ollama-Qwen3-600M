#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
base=(docker compose -f compose.yaml)
action=${1:-smoke}
case "$action" in
    smoke|lifecycle|fallback) ;;
    *) echo 'Usage: scripts/test.sh [smoke|lifecycle|fallback]' >&2; exit 1 ;;
esac

container=$("${base[@]}" ps -q ollama)
if [[ -z "$container" || "$container" == *$'\n'* ]]; then
    echo 'Start exactly one Ollama container in this Compose project first.' >&2
    exit 1
fi
compose=("${base[@]}")
device=$(docker exec "$container" printenv INFERENCE_DEVICE)
if [[ "$device" == gpu ]]; then
    compose+=(-f compose.gpu.yaml)
fi

volume_name() {
    docker inspect --format '{{range .Mounts}}{{if eq .Destination "/root/.ollama"}}{{.Name}}{{end}}{{end}}' "$1"
}

check_startup_cache() {
    local id=$1 started logs
    started=$(docker inspect --format '{{.State.StartedAt}}' "$id")
    logs=$(docker logs --since "$started" "$id" 2>&1)
    if [[ "$logs" != *"[ollama-init] Using cached model "* || "$logs" == *"[ollama-init] Downloading model "* ]]; then
        printf 'Expected the current startup to reuse the cached model.\n%s\n' "$logs" >&2
        exit 1
    fi
}

if [[ "$action" == lifecycle ]]; then
    original_volume=$(volume_name "$container")
    [[ -n "$original_volume" ]]
    "${compose[@]}" restart ollama
    "${compose[@]}" up -d --no-build --wait --wait-timeout 180 ollama
    test "$("${compose[@]}" ps -q ollama)" = "$container"
    check_startup_cache "$container"
    echo 'Restart recovered and reused the cached model.'

    "${compose[@]}" up -d --no-build --wait --wait-timeout 180 --force-recreate ollama
    replacement=$("${compose[@]}" ps -q ollama)
    test "$replacement" != "$container"
    test "$(volume_name "$replacement")" = "$original_volume"
    container=$replacement
    check_startup_cache "$container"
    echo 'Container recreation preserved the model volume and cached model.'
fi

if [[ "$action" == fallback ]]; then
    # Exercise a real GPU warm-up failure after the Docker GPU probe succeeds.
    # Use a temporary copy so the application's normal GPU override stays intact.
    if [[ "$device" != gpu ]]; then
        echo 'Deploy this test project in GPU mode before running the fallback test.' >&2
        exit 1
    fi
    fixture=$(mktemp -d)
    trap 'rm -rf -- "$fixture"' EXIT
    cp Dockerfile .dockerignore compose.yaml "$fixture/"
    cp -R scripts "$fixture/"
    if [[ -f .env ]]; then
        cp .env "$fixture/"
    fi
    sed 's/CUDA_VISIBLE_DEVICES: !reset null/CUDA_VISIBLE_DEVICES: "-1"/' compose.gpu.yaml >"$fixture/compose.gpu.yaml"
    original_volume=$(volume_name "$container")
    export COMPOSE_PROJECT_NAME
    COMPOSE_PROJECT_NAME=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$container")
    if ! result=$(OLLAMA_DEVICE=auto bash "$fixture/scripts/deploy.sh" 2>&1); then
        printf '%s\n' "$result" >&2
        exit 1
    fi
    if [[ "$result" != *"GPU startup failed. Recreating the Ollama service in CPU mode"* ]]; then
        printf 'Expected automatic CPU fallback after GPU startup failed.\n%s\n' "$result" >&2
        exit 1
    fi
    replacement=$("${base[@]}" ps -q ollama)
    test "$replacement" != "$container"
    test "$(volume_name "$replacement")" = "$original_volume"
    container=$replacement
    device=$(docker exec "$container" printenv INFERENCE_DEVICE)
    test "$device" = cpu
    check_startup_cache "$container"
    echo 'Automatic GPU startup fallback preserved the model volume and cached model.'
fi

test "$(docker inspect --format '{{.State.Health.Status}}' "$container")" = healthy
model=$(docker exec "$container" printenv INFERENCE_MODEL)
published=$(docker port "$container" 11434/tcp)
[[ "$published" =~ ^127\.0\.0\.1:[0-9]+$ ]]
python3 - "$published" "$model" "$device" <<'PY'
import json
import sys
from urllib.request import Request, build_opener, ProxyHandler

address, model, device = sys.argv[1:]
opener = build_opener(ProxyHandler({}))


def api(path, payload=None):
    body = None if payload is None else json.dumps(payload).encode()
    request = Request(f"http://{address}{path}", data=body,
                      headers={"Content-Type": "application/json"})
    with opener.open(request, timeout=120) as response:
        return json.load(response)


assert api("/api/version")["version"]
assert api("/api/show", {"model": model})["details"]
prompt = "Reply with just the word OK. /no_think"
native = api("/api/generate", {
    "model": model, "prompt": prompt, "stream": False, "think": False,
    "keep_alive": "2m", "options": {"num_predict": 32, "temperature": 0},
})
assert native["done"] and native["response"].strip(), native
print("Native API returned a generation from the initialized model.")

assert api("/v1/models")["data"]
completion = api("/v1/chat/completions", {
    "model": model, "messages": [{"role": "user", "content": prompt}],
    "max_tokens": 64, "temperature": 0, "reasoning_effort": "none",
})
assert completion["object"] == "chat.completion", completion
message = completion["choices"][0]["message"]
assert message["content"].strip(), completion
print("OpenAI-compatible API returned a chat completion.")

running = next(item for item in api("/api/ps")["models"] if item["model"] == native["model"])
assert (running["size_vram"] > 0) == (device == "gpu"), running
print(f"Runtime inference confirmed in {device} mode.")
PY

image=$(docker inspect --format '{{.Image}}' "$container")
# A one-shot client checks the stable alias from a different container.
docker run --rm --pull never --network shared-ai -e OLLAMA_HOST=http://ollama:11434 \
    --entrypoint /usr/bin/ollama "$image" show -- "$model" >/dev/null
echo 'Shared network alias resolved and served the model from another container.'
docker exec -e OLLAMA_HOST=http://127.0.0.1:11434 "$container" ollama ps
