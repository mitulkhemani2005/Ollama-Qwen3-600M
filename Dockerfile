ARG OLLAMA_VERSION=0.40.26
FROM ollama/ollama:${OLLAMA_VERSION}

COPY --chmod=755 scripts/entrypoint.sh scripts/healthcheck.sh /usr/local/bin/
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
