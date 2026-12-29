#!/bin/sh
set -eu

test -f /run/ollama-ready
export OLLAMA_HOST=http://127.0.0.1:11434
exec ollama show -- "${INFERENCE_MODEL:?Missing INFERENCE_MODEL}" >/dev/null
