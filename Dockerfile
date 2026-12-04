# syntax=docker/dockerfile:1

# essentia-tensorflow publishes manylinux wheels for x86_64 only, so this
# image is amd64. Python 3.12 is the newest interpreter it builds wheels for.
ARG BASE_IMAGE=docker.io/library/python
ARG BASE_TAG=3.12-slim
ARG VARIANT=cpu

FROM ${BASE_IMAGE}:${BASE_TAG} AS deps

# git lets setuptools-scm derive the version from the checkout. Pass
# SETUPTOOLS_SCM_PRETEND_VERSION instead when building without history.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl git \
    && rm -rf /var/lib/apt/lists/*

# --pre is required: essentia-tensorflow only publishes development releases.
ENV PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    VIRTUAL_ENV=/opt/venv \
    PATH=/opt/venv/bin:$PATH
RUN python -m venv "$VIRTUAL_ENV"

WORKDIR /src

# Dependencies first, from the project metadata plus an empty package, so
# this layer (essentia's 600 MB wheel included) survives source changes.
# Uninstalling harmonie afterwards keeps /opt/venv purely for dependencies.
COPY pyproject.toml README.md /src/
COPY harmonie/__init__.py /src/harmonie/
RUN SETUPTOOLS_SCM_PRETEND_VERSION=0.0.0 pip install --pre --no-compile . \
    && pip uninstall -y harmonie


FROM deps AS models

# Bake the models in so a container needs no network on first run. They get
# their own layer, keyed on features.py alone, because the host is a
# university server that is not always reachable; with the layer cached a
# code change no longer depends on it.
COPY harmonie/features.py /src/harmonie/
ENV XDG_CACHE_HOME=/opt/harmonie/cache \
    TQDM_DISABLE=1
RUN PYTHONPATH=/src python - <<'PY'
from harmonie.features import prefetch_models

# False means the style classifier is missing: tracks would be analysed with no
# genre data at all, so fail the build rather than ship that.
if not prefetch_models():
    raise SystemExit("model download failed")
PY

# The lock files are download coordination, not payload.
RUN find /opt/harmonie/cache -name '*.lock' -delete


FROM models AS build

ARG GIT_REF="" \
    REPO_URL="https://github.com/mxschll/harmonie" \
    SETUPTOOLS_SCM_PRETEND_VERSION="" \
    VERSION=""

COPY . /src
RUN set -eu; \
    ref=""; \
    git_ref_lower="$(printf '%s' "${GIT_REF}" | tr '[:upper:]' '[:lower:]')"; \
    case "${git_ref_lower}" in \
        ""|dev|devel|local) ;; \
        latest) \
            ref="$(git ls-remote --tags --sort=-v:refname "${REPO_URL}.git" 'v*' | awk -F'/' '!/\^\{\}$/ {print $NF; exit}')"; \
            if [ -z "${ref}" ]; then \
                printf 'Error: could not resolve latest tag from %s\n' "${REPO_URL}" >&2; \
                exit 1; \
            fi; \
            find /src -mindepth 1 -maxdepth 1 -exec rm -rf {} +; \
            curl -sfL "${REPO_URL}/archive/${ref}.tar.gz" | tar -xz -C /src --strip-components=1; \
            ;; \
        *) \
            ref="${GIT_REF}"; \
            find /src -mindepth 1 -maxdepth 1 -exec rm -rf {} +; \
            curl -sfL "${REPO_URL}/archive/${ref}.tar.gz" | tar -xz -C /src --strip-components=1; \
            ;; \
    esac; \
    pretend="${SETUPTOOLS_SCM_PRETEND_VERSION}"; \
    ver="${VERSION:-${ref}}"; \
    if [ -z "${pretend}" ] && printf '%s' "${ver#v}" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$'; then \
        pretend="${ver#v}"; \
    fi; \
    if [ -n "${pretend}" ]; then \
        export SETUPTOOLS_SCM_PRETEND_VERSION="${pretend}"; \
    fi; \
    pip wheel --pre --no-deps --wheel-dir /tmp/dist /src; \
    pip install --pre --no-deps --no-compile /tmp/dist/*.whl; \
    mkdir -p /opt/harmonie; \
    python -c "import harmonie; print(harmonie.__version__)" > /opt/harmonie/version

# Fail the build rather than the first scan if the native stack is broken.
# Decoding after importing essentia checks that its bundled FFmpeg and PyAV's
# coexist in one process.
RUN python - <<'PY'
import wave
from pathlib import Path

import essentia.standard  # noqa: F401
from harmonie.features import decode_mono

p = Path("/tmp/probe.wav")
with wave.open(str(p), "wb") as w:
    w.setnchannels(2)
    w.setsampwidth(2)
    w.setframerate(44100)
    w.writeframes(bytes(4 * 4410))
audio, rate = decode_mono(p)
assert rate == 44100 and audio.size == 4410, (rate, audio.size)
print("native stack ok")
PY


FROM ${BASE_IMAGE}:${BASE_TAG} AS runtime-base

ARG DEBIAN_FRONTEND=noninteractive

# libgomp is the OpenMP runtime TensorFlow links against; gosu enables PUID/PGID
# privilege dropping when started as root.
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        gosu \
        libgomp1 \
    && rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/* /tmp/* /var/tmp/* \
    && mkdir -p /data /music \
    && chmod 777 /data /music

COPY --from=deps /opt/venv /opt/venv
COPY --from=models /opt/harmonie/cache /opt/harmonie/cache
COPY --chmod=755 docker/banner.sh /usr/local/bin/harmonie-banner
COPY --chmod=755 docker/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN printf '\nalias ls="ls --color=auto"\n/usr/local/bin/harmonie-banner\n' >> /etc/bash.bashrc

# The library always lives at /music inside the container and the database
# always at /data. Keeping those fixed is what makes the database portable:
# the paths stored in it are container paths, identical on every host.
ENV PATH=/opt/venv/bin:$PATH \
    PIP_DISABLE_PIP_VERSION_CHECK=1 \
    PIP_NO_CACHE_DIR=1 \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    XDG_CACHE_HOME=/opt/harmonie/cache \
    HARMONIE_DATA_DIR=/data \
    HARMONIE_LIBRARIES=/music \
    HARMONIE_HOST=0.0.0.0 \
    HARMONIE_PORT=8842


FROM runtime-base AS runtime-cpu


FROM runtime-base AS runtime-gpu

ENV NVIDIA_VISIBLE_DEVICES=all \
    NVIDIA_DRIVER_CAPABILITIES=compute,utility

# Install CUDA 11 & cuDNN 8 runtime libraries matching essentia-tensorflow's TF 2.5
RUN pip install --no-input --no-cache-dir --no-compile \
        nvidia-cuda-runtime-cu11 \
        nvidia-cublas-cu11 \
        nvidia-cufft-cu11 \
        nvidia-curand-cu11 \
        nvidia-cusolver-cu11 \
        nvidia-cusparse-cu11 \
        "nvidia-cudnn-cu11<9" \
    && find /opt/venv/lib/python*/site-packages/nvidia \( -type d -name include -o -name '*.a' \) -exec rm -rf {} + \
    && find /opt/venv/lib/python*/site-packages/nvidia -mindepth 2 -maxdepth 2 -type d -name lib | sort -u > /etc/ld.so.conf.d/nvidia-cuda.conf \
    && ldconfig \
    && rm -rf /root/.cache


FROM runtime-${VARIANT} AS final

# Install only the harmonie wheel so app releases produce a ~220 KB layer delta
RUN --mount=type=bind,from=build,source=/tmp/dist,target=/tmp/dist \
    --mount=type=bind,from=build,source=/opt/harmonie/version,target=/tmp/version \
    pip install --no-input --no-cache-dir --no-compile --no-deps /tmp/dist/*.whl \
    && mkdir -p /opt/harmonie \
    && cp /tmp/version /opt/harmonie/version \
    && rm -rf /root/.cache

ARG BASE_IMAGE \
    BASE_IMAGE_DIGEST \
    BASE_TAG \
    BUILD_DATE \
    IMAGE_NAME="harmonie" \
    REPO_URL="https://github.com/mxschll/harmonie" \
    VCS_REF \
    VERSION=""

ENV BASE_IMAGE_NAME="${BASE_IMAGE}:${BASE_TAG}"

LABEL org.opencontainers.image.authors="Maximilian Schöll <mxschll@users.noreply.github.com>" \
      org.opencontainers.image.base.digest="${BASE_IMAGE_DIGEST}" \
      org.opencontainers.image.base.name="${BASE_IMAGE_NAME}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.description="Harmonie audio similarity service" \
      org.opencontainers.image.documentation="${REPO_URL}/blob/main/DOCKER.md" \
      org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.source="${REPO_URL}" \
      org.opencontainers.image.title="${IMAGE_NAME}" \
      org.opencontainers.image.url="${REPO_URL}" \
      org.opencontainers.image.version="${VERSION}"

WORKDIR /data

EXPOSE 8842

HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
    CMD ["python", "-c", "import os, urllib.request; urllib.request.urlopen(f\"http://127.0.0.1:{os.environ.get('HARMONIE_PORT', '8842')}/health\", timeout=4)"]

# `docker run image` serves; `docker run image scan` runs one pass and exits.
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["serve"]
