#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
base=(docker compose -f compose.yaml)
gpu=("${base[@]}" -f compose.gpu.yaml)
gpu_unavailable=42

exec 9>.ollama-deploy.lock
flock -n 9 || { echo 'Another deployment is running in this checkout.' >&2; exit 1; }

# Let Compose parse .env and apply the shell environment's normal precedence.
settings=$("${base[@]}" config --environment)
mode=auto
wait_seconds=900
while IFS='=' read -r key value; do
    case "$key" in
        OLLAMA_DEVICE) mode=${value:-auto} ;;
        OLLAMA_DEPLOY_TIMEOUT) wait_seconds=${value:-900} ;;
    esac
done <<< "$settings"
case "$mode" in
    auto|gpu|cpu) ;;
    *) echo 'OLLAMA_DEVICE must be auto, gpu, or cpu.' >&2; exit 1 ;;
esac
if [[ ! "$wait_seconds" =~ ^[1-9][0-9]{0,5}$ ]]; then
    echo 'OLLAMA_DEPLOY_TIMEOUT must be a positive number of seconds (up to 999999).' >&2
    exit 1
fi

docker info --format '{{.ServerVersion}}' >/dev/null
"${base[@]}" build ollama
image=$("${base[@]}" config --images ollama)

is_gpu_runtime_error() {
    grep -Eiq 'could not select device driver.*gpu|unknown or invalid runtime name: nvidia|nvidia-container-(cli|runtime|toolkit):|failed to inject CDI devices.*nvidia' <<< "$1"
}

probe_gpu() {
    local output registered status
    if command -v nvidia-smi >/dev/null; then
        timeout 10 nvidia-smi --query-gpu=name,driver_version,compute_cap --format=csv,noheader ||
            echo 'Host nvidia-smi failed. Checking the Docker engine directly.' >&2
    fi
    registered=$(docker info --format '{{if index .Runtimes "nvidia"}}yes{{end}}') || return 1
    if [[ "$registered" != yes ]]; then
        echo 'Docker has no named NVIDIA runtime. Checking Docker GPU access directly.' >&2
    fi

    if output=$(docker run --rm --pull never --network none --gpus all \
        -e NVIDIA_DRIVER_CAPABILITIES=compute,utility --entrypoint timeout \
        "$image" 15 nvidia-smi --query-gpu=driver_version,compute_cap --format=csv,noheader,nounits 2>&1); then
        if awk -F, '
            $1 ~ /^[[:space:]]*[0-9]+\./ && $2 ~ /^[[:space:]]*[0-9]+\.[0-9]+/ {
                driver = int($1)
                capability = $2 + 0
                if (capability >= 5 && driver >= (capability <= 6.2 ? 570 : 550)) supported = 1
            }
            END { exit !supported }
        ' <<< "$output"; then
            printf 'Docker can access a supported NVIDIA GPU (driver, compute capability):\n%s\n' "$output"
            return 0
        fi
        printf 'No supported NVIDIA GPU was reported by Docker. nvidia-smi output:\n%s\n' "$output" >&2
        return "$gpu_unavailable"
    else
        status=$?
        printf 'Docker GPU probe failed:\n%s\n' "$output" >&2
        # A status below 125 comes from timeout or nvidia-smi in the probe.
        # Docker uses 125 for its own failures, including unrelated errors.
        if (( status < 125 )) || is_gpu_runtime_error "$output" ||
            grep -Eiq 'failed to initialize NVML|nvidia-smi.*(no such file|not found)' <<< "$output"; then
            return "$gpu_unavailable"
        fi
        return 1
    fi
}

start_service() {
    local selected=$1
    shift
    local output id state health exit_code restarts deadline started logs

    started=$(docker info --format '{{.SystemTime}}') || return 1
    if ! output=$("$@" up -d --no-build ollama 2>&1); then
        printf '%s\n' "$output" >&2
        if [[ "$selected" == gpu ]] && is_gpu_runtime_error "$output"; then
            return "$gpu_unavailable"
        fi
        return 1
    fi
    printf '%s\n' "$output"
    id=$("$@" ps -a -q ollama) || return 1
    if [[ -z "$id" || "$id" == *$'\n'* ]]; then
        echo 'Expected exactly one Ollama container.' >&2
        return 1
    fi

    deadline=$((SECONDS + wait_seconds))
    while (( SECONDS < deadline )); do
        output=$(docker inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}} {{.State.ExitCode}} {{.RestartCount}}' "$id") ||
            return 1
        read -r state health exit_code restarts <<< "$output"
        if [[ "$state" == running && "$health" == healthy ]]; then
            printf 'Ollama is healthy in %s mode.\n' "$selected"
            return 0
        fi
        # Docker may already have begun another startup when polling after a
        # fast failure. Look for the entrypoint's errors from this deployment.
        if (( restarts > 0 )); then
            logs=$(docker logs --since "$started" --tail 120 "$id" 2>&1) || logs=
            if [[ "$selected" == gpu && "$logs" == *"[ollama-init] GPU startup error:"* ]]; then
                printf '%s\n' "$logs" >&2
                return "$gpu_unavailable"
            fi
            if [[ "$logs" == *"[ollama-init] Startup error:"* ]]; then
                printf '%s\n' "$logs" >&2
                return 1
            fi
        fi
        if [[ "$state" == restarting || "$state" == exited || "$state" == dead || "$health" == unhealthy ]]; then
            docker logs --tail 60 "$id" >&2 || true
            if [[ "$selected" == gpu && "$exit_code" == "$gpu_unavailable" ]]; then
                return "$gpu_unavailable"
            fi
            printf 'Ollama startup failed (%s, %s, exit %s).\n' "$state" "$health" "$exit_code" >&2
            return 1
        fi
        sleep 1
    done
    docker logs --tail 60 "$id" >&2 || true
    printf 'Ollama did not become healthy within %s seconds.\n' "$wait_seconds" >&2
    return 1
}

selected=cpu
if [[ "$mode" != cpu ]]; then
    if probe_gpu; then
        selected=gpu
    else
        status=$?
        if [[ "$status" != "$gpu_unavailable" ]]; then
            echo 'GPU probe encountered a deployment error.' >&2
            exit 1
        fi
        if [[ "$mode" == gpu ]]; then
            echo 'GPU mode requires a compatible NVIDIA GPU, driver, and working Docker GPU access.' >&2
            exit 1
        fi
        echo 'GPU acceleration is unavailable. Selecting CPU mode.' >&2
    fi
fi

if ! docker network inspect shared-ai >/dev/null 2>&1; then
    docker network create --driver bridge shared-ai ||
        docker network inspect shared-ai >/dev/null
fi

if [[ "$selected" == gpu ]]; then
    if start_service gpu "${gpu[@]}"; then
        exit 0
    else
        status=$?
        if [[ "$status" != "$gpu_unavailable" ]]; then
            exit 1
        fi
        if [[ "$mode" == gpu ]]; then
            echo 'GPU mode was required and NVIDIA initialization failed. Review the startup logs above.' >&2
            exit 1
        fi
        echo 'GPU startup failed. Recreating the Ollama service in CPU mode with the same model volume.' >&2
    fi
fi

start_service cpu "${base[@]}"
