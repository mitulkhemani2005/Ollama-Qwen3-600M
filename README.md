# Ollama inference server

One Ollama container serves [Qwen3 0.6B](https://ollama.com/library/qwen3:0.6b) for Nova AI, Origin AI, and other clients. The model is downloaded on first start and stored in a named Docker volume. The host port is bound to loopback, and trusted containers use the external `shared-ai` network.

| Client location | Native Ollama base URL | OpenAI-compatible base URL |
| --- | --- | --- |
| On the Docker host | `http://localhost:11434` | `http://localhost:11434/v1` |
| On `shared-ai` | `http://ollama:11434` | `http://ollama:11434/v1` |

## Deploy on Ubuntu Server

1. Install Docker Engine 28 or newer and the Docker Compose plugin 2.30 or newer using the [Docker Ubuntu installation guide](https://docs.docker.com/engine/install/ubuntu/). Use an account that already has access to the Docker daemon or prefix Docker commands with `sudo`.
2. Install Git and Python 3 if needed. Python is used only by the verification script.

   ```sh
   sudo apt-get update
   sudo apt-get install -y git python3
   docker version
   docker compose version
   ```

3. If the server has an NVIDIA GPU, finish the [GPU setup](#nvidia-gpu-setup) before deploying. From a Docker-enabled shell on the host, run the following.

   ```sh
   git clone https://github.com/mitulkhemani2005/Ollama-Qwen3-600M.git
   cd Ollama-Qwen3-600M
   cp .env.example .env
   bash scripts/deploy.sh
   bash scripts/test.sh
   ```

   If your account requires root to access Docker, use `sudo bash scripts/deploy.sh` and `sudo bash scripts/test.sh`. The first deployment needs outbound access to Docker Hub and the Ollama model registry. Allow time and disk space for the base image and model layers.

### Device selection

| `OLLAMA_DEVICE` | Behavior with `scripts/deploy.sh` |
| --- | --- |
| `auto` | Probe Docker GPU access and prefer GPU. If the NVIDIA runtime or the model's GPU initialization fails, deploy the same service on CPU using the same volume. |
| `gpu` | Require a compatible NVIDIA GPU and successful GPU or mixed CPU/GPU warm-up. Report a startup failure if this requirement cannot be met. |
| `cpu` | Skip GPU detection and run the CPU Compose configuration. |

The host script checks the NVIDIA driver and compute capability through a disposable `nvidia-smi` invocation in Docker before creating the Ollama service. It treats registry, storage, port conflicts, model download failures, and general deployment timeouts as errors. The service checks that the model can use GPU memory before becoming healthy in GPU mode. Initial GPU warm-up can take a few minutes while CUDA compiles kernels. The model volume retains that cache across redeployments. After repairing GPU access, rerun the host script to select GPU again.

```sh
OLLAMA_DEVICE=cpu bash scripts/deploy.sh
OLLAMA_DEVICE=gpu bash scripts/deploy.sh
```

### Manual Docker Compose

Create the shared network once per host.

```sh
docker network inspect shared-ai >/dev/null 2>&1 || docker network create shared-ai
```

Choose one of the following commands from the repository checkout. Use the same Compose project across updates so both modes use the same service and model volume.

For CPU deployments, use the base configuration.

```sh
docker compose -f compose.yaml up -d --build --wait --wait-timeout 900
```

For NVIDIA GPU deployments, add the GPU override.

```sh
docker compose -f compose.yaml -f compose.gpu.yaml up -d --build --wait --wait-timeout 900
```

### NVIDIA GPU setup

The pinned Ollama release supports NVIDIA compute capability 5.0 or newer with driver 550 or newer. GPUs with compute capability 5.0 through 6.2 need driver 570 or newer. Install a compatible Ubuntu NVIDIA driver and confirm that `nvidia-smi` on the host lists the GPU. [Ollama hardware support for the pinned release](https://github.com/ollama/ollama/blob/v0.40.26/docs/gpu.mdx)

Install the NVIDIA Container Toolkit from NVIDIA's package repository. For rootful Docker, configure the runtime and restart Docker as shown below. Follow NVIDIA's rootless instructions if you run rootless Docker. Restarting Docker may interrupt other deployments on the host. [NVIDIA Container Toolkit installation](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html)

```sh
nvidia-smi
sudo nvidia-ctk runtime configure --runtime=docker
sudo systemctl restart docker
docker run --rm --gpus all --entrypoint nvidia-smi ollama/ollama:0.40.26
```

## Deploy from GitHub in Coolify

1. On the destination Docker server, create the network once with `docker network create shared-ai`.
2. In the target project, create an Application from the GitHub repository. Select branch `main`, choose Docker Compose, and set the base directory to `/`.
3. Set Docker Compose Location to `/compose.yaml` for CPU. For NVIDIA GPU, configure the host prerequisites first, then set the location to `/compose.coolify-gpu.yaml` in the same Application. This file includes the base and GPU override in one Compose configuration.
4. In Advanced → Docker Compose → Compose deployment, select **Raw (deploy file as-is)**. Leave Domains empty and disable preview deployments for this Application. The loopback port and shared alias are reserved for the single production instance.
5. Set any overrides from the table below in the Application environment settings. Make `OLLAMA_VERSION` available at build time if you override it. Deploy and use the runtime logs to check model initialization.

Coolify's Git-based Compose workflow selects a fixed Compose definition. Automatic GPU selection and fallback are available through `scripts/deploy.sh` directly on the Docker host. To switch modes in Coolify, change the Compose location on the existing Application and redeploy it. Keep that Application's project and model volume when switching. [Coolify Git-based Compose deployment](https://coolify.io/docs/applications/builds/docker-compose)

## Configuration

Edit `.env` for host deployment. Exported shell values override matching entries in `.env`. Rerun deployment to apply changes.

| Variable | Default | Purpose |
| --- | --- | --- |
| `OLLAMA_MODEL` | `qwen3:0.6b` | Local chat model pulled at startup |
| `OLLAMA_PORT` | `11434` | Published loopback port. The container and shared network always use `11434`. |
| `OLLAMA_VERSION` | `0.40.26` | Official Ollama image tag used at build time |
| `OLLAMA_DEVICE` | `auto` | Device selection for the host script |
| `OLLAMA_DEPLOY_TIMEOUT` | `900` | Seconds the host script waits for health after starting the service |
| `OLLAMA_CONTEXT_LENGTH` | `4096` | Default context length |
| `OLLAMA_NUM_PARALLEL` | `1` | Parallel requests per model |
| `OLLAMA_MAX_LOADED_MODELS` | `1` | Limit on simultaneously loaded models |
| `OLLAMA_KEEP_ALIVE` | `10m` | Default duration a model stays loaded after use |

The local API has no authentication. Use only the loopback mapping and attach trusted applications to `shared-ai`. Keep this service out of public proxy routes. Clients can pull additional models and make management requests via the native API. Ollama cloud features are disabled. [Ollama environment settings](https://github.com/ollama/ollama/blob/v0.40.26/envconfig/config.go)

## Connect Nova AI and Origin AI

In each application's provider settings, select Ollama or OpenAI-compatible and enter the corresponding base URL from the table above. Set the model ID to `qwen3:0.6b`. If an OpenAI SDK requires an API key value, use a placeholder such as `ollama`.

In each application's Compose stack, attach the service that makes inference requests to the existing `shared-ai` network alongside any networks it already uses. Apply the same network definition to Git-based Coolify applications on the same Docker server.

```yaml
services:
  backend:
    networks:
      - default
      - shared-ai

networks:
  shared-ai:
    name: shared-ai
    external: true
```

Use `ollama` as the hostname from containers. Inside a client container, `localhost` refers to that client. [Ollama OpenAI-compatible API](https://docs.ollama.com/api/openai-chat-completions)

## Verify and operate

```sh
curl -fsS http://localhost:11434/api/tags
curl -fsS http://localhost:11434/v1/models
docker compose ps
docker compose logs -f ollama
docker stats "$(docker compose ps -q ollama)"
```

After making an inference request, run `docker compose exec ollama ollama ps`. The `PROCESSOR` column shows the CPU/GPU split for the loaded model. [Ollama FAQ](https://docs.ollama.com/faq)

```sh
bash scripts/test.sh             # Live native API, OpenAI API, runtime device, and shared network
bash scripts/test.sh lifecycle   # Also restart and recreate, verifying the cached model and volume
bash scripts/test.sh fallback    # Force a GPU warm-up failure and verify automatic CPU redeployment
```

Use the lifecycle and fallback checks on a test deployment because they interrupt requests. The fallback check requires a working GPU deployment with the default Qwen3 model and leaves that project on CPU. Set the same `COMPOSE_PROJECT_NAME` and Compose variable values used to deploy the test project when running these checks. Only one deployment should serve the `ollama` alias on `shared-ai` at a time.

`docker compose down` removes the container while retaining its model volume. Omit the `--volumes` flag when preserving models. The production volume is named `ollama-qwen3_models` for the default host project.
