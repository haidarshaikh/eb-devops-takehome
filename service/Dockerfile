# syntax=docker/dockerfile:1
# Tag for humans, multi-arch index digest for reproducible builds.
ARG PY_IMAGE=python:3.14.11-alpine3.25@sha256:9d944bbbe74e157fd2489f44c5217fdf29c5edde90a11f1a99626570ae0ce193

# ---- test: a red unit test fails the image build ----
FROM ${PY_IMAGE} AS test
WORKDIR /src
COPY app/ app/
COPY tests/ tests/
RUN python -m unittest discover -s tests && touch /tests-passed

# ---- build: precompile bytecode so the runtime never writes to its filesystem ----
FROM ${PY_IMAGE} AS build
WORKDIR /out
COPY app/ app/
RUN python -m compileall -q --invalidation-mode unchecked-hash app

# ---- runtime ----
FROM ${PY_IMAGE} AS runtime
LABEL org.opencontainers.image.title="demo-service" \
      org.opencontainers.image.description="Returns app name, version and pod name as JSON"
ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PORT=8080
# apk upgrade: pull Alpine security fixes released after the pinned base was built.
# pip/setuptools are useless at runtime and a common source of scanner findings.
RUN apk upgrade --no-cache \
 && rm -rf /usr/local/lib/python3.14/site-packages/pip* \
           /usr/local/lib/python3.14/site-packages/setuptools* \
           /usr/local/lib/python3.14/ensurepip \
           /usr/local/bin/pip* \
 && addgroup -S -g 10001 app \
 && adduser -S -D -H -u 10001 -G app app
WORKDIR /app
# BuildKit skips stages nothing depends on; this copy makes the test stage always run.
COPY --from=test /tests-passed /tmp/tests-passed
COPY --from=build --chown=root:root --chmod=0555 /out/app ./app
# Numeric so Kubernetes runAsNonRoot can verify it.
USER 10001:10001
EXPOSE 8080
# Docker only; Kubernetes uses the chart's probes instead.
HEALTHCHECK --interval=15s --timeout=3s --start-period=5s --retries=3 \
  CMD ["python", "-c", "import os, urllib.request; urllib.request.urlopen(f'http://127.0.0.1:{os.environ[\"PORT\"]}/healthz', timeout=2)"]
ENTRYPOINT ["python", "-m", "app"]
