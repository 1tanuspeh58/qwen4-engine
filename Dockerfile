# syntax=docker/dockerfile:1
#
# Engine image for llama.cpp with qwen4exp support (Qwen4-35B-A3B-Hermes).
# Weights are NOT baked in: fetch-weights.sh downloads them at container start
# into /workspace/models/<subdir>/ from the pinned revisions in models.tsv.
#
# Every decision below carries the source it came from:
#   step 3.5  — content and measured sizes of the official pinned image;
#   step 3.5b — delivery: registry, public package, where to build, layout (R1-R9);
#   step 3.7  — CUDA arch: 89-real only (SASS, no PTX);
#   step 3.4v — runtime launch command and its 13-item verification checklist;
#   build-quality research 19.12.2026 — the four deltas implemented here:
#     (1) shallow pinned fetch instead of a full clone  -> git fetch --depth 1;
#     (2) a GPU-free smoke test of the produced binary  -> llama-server --version;
#     (3) ccache — NOT implemented (hypothesis, measured in step 13; BuildKit
#         layer cache type=gha already covers repeat builds);
#     (4) upstream --target/LLAMA_ARG_* entrypoints — no conflict with start.sh.
#
# Build (no GPU needed, ~4 vCPU / 16 GB / 14 GB disk on GitHub-hosted ubuntu-24.04):
#   docker build \
#     --build-arg LLAMA_COMMIT=ef7927ca1fc26053df1b433f57eb703191150fe7 \
#     --build-arg CUDA_ARCH=89-real \
#     -t qwen4-engine:b13360-89 .

ARG CUDA_VERSION=12.8.1
ARG UBUNTU_VERSION=24.04

FROM nvidia/cuda:${CUDA_VERSION}-devel-ubuntu${UBUNTU_VERSION} AS build

ARG LLAMA_COMMIT=ef7927ca1fc26053df1b433f57eb703191150fe7
# Ada/sm_89 only: -real means SASS device code, no PTX. PTX from CUDA 12.8 cannot be
# JIT-ed by the 12.4-era drivers still present on part of the Clore fleet, so SASS-only
# is the safer choice; sm_89 covers the accepted card class (RTX 4090, step 3.3).
# Escape hatch for a different card class: --build-arg CUDA_ARCH="89-real;86-real".
ARG CUDA_ARCH=89-real

ENV DEBIAN_FRONTEND=noninteractive

# CUDA 12.8 supports Ubuntu 24.04 with its stock GCC 13.2 (NVIDIA CUDA Installation
# Guide 12.8, table 1), so no extra toolchain is installed.
RUN apt-get update && apt-get install -y --no-install-recommends \
        git cmake build-essential libssl-dev libgomp1 ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src
# Delta 1 (build-quality research): a full clone of llama.cpp is ~1 GB of history on a
# runner with 14 GB of disk. Fetch exactly the pinned commit instead; GitHub serves
# fetch-by-SHA. The qwen4exp guard proves the checkout is the tree we expect.
RUN git init -q . \
    && git remote add origin https://github.com/ggml-org/llama.cpp \
    && git fetch --depth 1 origin ${LLAMA_COMMIT} \
    && git checkout -q FETCH_HEAD \
    && test -f src/models/qwen4exp.cpp

RUN cmake -B build \
        -DGGML_NATIVE=OFF \
        -DGGML_CUDA=ON \
        -DGGML_BACKEND_DL=ON \
        -DGGML_CPU_ALL_VARIANTS=ON \
        -DLLAMA_BUILD_TESTS=OFF \
        -DLLAMA_BUILD_EXAMPLES=OFF \
        -DCMAKE_CUDA_ARCHITECTURES=${CUDA_ARCH} \
        -DCMAKE_EXE_LINKER_FLAGS=-Wl,--allow-shlib-undefined \
    && cmake --build build --config Release -j"$(nproc)" \
    && test -x build/bin/llama-server


FROM nvidia/cuda:${CUDA_VERSION}-runtime-ubuntu${UBUNTU_VERSION}

ARG LLAMA_COMMIT=ef7927ca1fc26053df1b433f57eb703191150fe7

LABEL org.opencontainers.image.title="qwen4-engine" \
      org.opencontainers.image.description="llama.cpp server with qwen4exp, weights fetched at runtime" \
      org.opencontainers.image.source="https://github.com/ggml-org/llama.cpp" \
      org.opencontainers.image.revision="${LLAMA_COMMIT}"

ENV DEBIAN_FRONTEND=noninteractive
# hadolint DL4006: the upgrade block pipes dpkg-query into grep, so the shell must carry
# pipefail; bash is present in the Ubuntu base.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]
# The pinned CUDA base ships Ubuntu packages older than the fixes Trivy reports against the
# final image (20 HIGH on nvidia/cuda:12.8.1-runtime-ubuntu24.04: apt, glibc, openssl,
# shadow-utils). Docker documents rebuilding with updated dependencies as the way to keep an
# image patched, and the distro upgrades are what close those CVEs. The CUDA packages
# themselves are held for that one upgrade -- apt-mark(8): hold "will prevent the package from
# being automatically installed, upgraded or removed" -- because a plain upgrade moves
# cuda-compat-12-8 and the cuda-toolkit config packages, changing driver compatibility on the
# card this image is built for. Measured on the base image: cuda drift 0 lines with the hold,
# +64 MiB image size. The hold is released again so the published image carries no hidden pin.
RUN apt-get update \
    && dpkg-query -W -f='${binary:Package}\n' | grep -E '^(cuda|libnvidia)' | xargs apt-mark hold > /dev/null \
    && apt-get upgrade -y --no-install-recommends \
    && apt-get install -y --no-install-recommends curl ca-certificates libgomp1 \
    && dpkg-query -W -f='${binary:Package}\n' | grep -E '^(cuda|libnvidia)' | xargs apt-mark unhold > /dev/null \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY --from=build /src/build/bin/ /app/
# models.tsv is the single source of truth for the three files (two shards + LoRA):
# repository, path, byte count, sha256, revision. fetch-weights.sh reads it.
COPY fetch-weights.sh start.sh models.tsv /app/
RUN chmod +x /app/fetch-weights.sh /app/start.sh

# Shared objects sit in /app next to the binaries. The build-tree RUNPATH recorded by CMake
# points at /src/build/bin and only resolves through its trailing ":" (current directory),
# so the loader path is set explicitly instead of relying on WORKDIR.
ENV LD_LIBRARY_PATH=/app:${LD_LIBRARY_PATH}

# Model lives outside the image; mount or download into /workspace/models.
# MODEL_REPO / MODEL_FILE / MODEL_BYTES are gone: models.tsv carries them (step 3.5b).
# LLAMA_ARGS is consumed by start.sh; the accepted value (step 3.4v) is:
#   -np 3 -kvu --kv-unified-per-slot 131072 -ctk q8_0 -ctv q8_0 -fa on -cmoe
#   --cache-ram 8192 --cache-idle-slots -b 2048 -ub 512 -fit off --metrics --jinja
#   --alias qwen4-35b-a3b
ENV MODEL_DIR=/workspace/models \
    LLAMA_ARGS=""

# Delta 2: prove the produced binary loads and reports its build metadata on a machine
# with no GPU and no driver. llama_print_build_info only writes strings
# (common/build-info.cpp.in:32-35) and the option handler exits right after
# (common/arg.cpp:1442-1447) — the CUDA backend is linked but never initialised.
RUN /app/llama-server --version

EXPOSE 8080
ENTRYPOINT ["/app/start.sh"]
