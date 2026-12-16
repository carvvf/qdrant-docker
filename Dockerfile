# syntax=docker/dockerfile:1
# Local and CI entrypoints resolve the release tag, commit, and image digests.
ARG QDRANT_SOURCE_REPOSITORY=https://github.com/qdrant/qdrant.git
ARG QDRANT_SOURCE_REF
ARG QDRANT_SOURCE_REVISION
# Every resolved build passes the Ubuntu reference and release from
# UBUNTU_SERIES in tools/lib/build_inputs.sh. This default serves direct builds
# only, as BuildKit requires a valid default for an ARG used in FROM;
# tests/test_build_inputs.py keeps it equal to UBUNTU_SERIES.
ARG UBUNTU_BASE_IMAGE=ubuntu:26.04

# hadolint ignore=DL3006
FROM debian:13-slim AS source
ARG QDRANT_SOURCE_REPOSITORY
ARG QDRANT_SOURCE_REF
ARG QDRANT_SOURCE_REVISION

# Every apt command that downloads goes through build/retry.sh, mounted for the command
# only: the index update and the package downloads of upgrade and install are retried
# with growing pauses while a distribution mirror is mid-sync or unreachable.
# --error-on=any makes an unreachable source an error, and so a retry, too: apt only
# warns about it, and the install would then fail on a missing index.
# hadolint ignore=DL3008
RUN --mount=type=bind,source=build/retry.sh,target=/mnt/retry.sh \
    sh /mnt/retry.sh apt-get update --error-on=any \
    && sh /mnt/retry.sh apt-get install -y --no-install-recommends ca-certificates git \
    && rm -rf /var/lib/apt/lists/*

RUN test -n "${QDRANT_SOURCE_REF}" \
    && test -n "${QDRANT_SOURCE_REVISION}" \
    && git clone --depth 1 --branch "${QDRANT_SOURCE_REF}" \
      "${QDRANT_SOURCE_REPOSITORY}" /qdrant \
    && actual_revision="$(git -C /qdrant rev-parse HEAD)" \
    && test "${actual_revision}" = "${QDRANT_SOURCE_REVISION}" \
    && printf '%s\n' "${actual_revision}" > /qdrant-source-revision

# Keep this toolchain aligned with the upstream Qdrant v1.19 build definition.
FROM lukemathwalker/cargo-chef:latest-rust-1.100.1-bookworm AS chef
WORKDIR /qdrant

FROM chef AS planner
COPY --from=source /qdrant /qdrant
RUN cargo chef prepare --recipe-path recipe.json

FROM chef AS builder
ARG QDRANT_SOURCE_REVISION
WORKDIR /qdrant

# hadolint ignore=DL3008
RUN --mount=type=cache,target=/usr/local/cargo/registry,id=qdrant-cargo-registry,sharing=locked \
    --mount=type=bind,source=build/retry.sh,target=/mnt/retry.sh \
    sh /mnt/retry.sh apt-get update --error-on=any \
    && sh /mnt/retry.sh apt-get install -y --no-install-recommends \
      clang \
      cmake \
      g++ \
      gcc \
      jq \
      libprotobuf-dev \
      libunwind-dev \
      lld \
      pkg-config \
      protobuf-compiler \
    && rustup component add rustfmt \
    && cargo install cargo-sbom --locked \
    && rm -rf /var/lib/apt/lists/*

COPY --from=planner /qdrant/recipe.json recipe.json
RUN --mount=type=cache,target=/qdrant/target,id=qdrant-cargo-target,sharing=locked \
    --mount=type=cache,target=/usr/local/cargo/registry,id=qdrant-cargo-registry,sharing=locked \
    cargo chef cook --release --features stacktrace --recipe-path recipe.json

ARG MOLD_VERSION=3.0.0
# hadolint ignore=DL4006
RUN mkdir -p /opt/mold \
    && curl --fail --silent --show-error --location \
      "https://github.com/rui314/mold/releases/download/v${MOLD_VERSION}/mold-${MOLD_VERSION}-x86_64-linux.tar.gz" \
      | tar -xz --strip-components=1 -C /opt/mold

COPY --from=source /qdrant /qdrant
ENV GIT_COMMIT_ID=${QDRANT_SOURCE_REVISION}
# The release binary is copied out of the cache-mounted target dir before the
# mount is detached, since cache mount contents are not persisted in the layer.
RUN --mount=type=cache,target=/qdrant/target,id=qdrant-cargo-target,sharing=locked \
    --mount=type=cache,target=/usr/local/cargo/registry,id=qdrant-cargo-registry,sharing=locked \
    PATH="/opt/mold/bin:${PATH}" \
    RUSTFLAGS="-C link-arg=-fuse-ld=mold" \
    cargo build --release --features stacktrace --bin qdrant \
    && mkdir /static \
    && STATIC_DIR=/static ./tools/sync-web-ui.sh \
    && cargo sbom > /qdrant/qdrant.spdx.json \
    && cp /qdrant/target/release/qdrant /qdrant/qdrant-bin

# The workflow resolves this mutable tag to an immutable manifest digest.
# hadolint ignore=DL3006
FROM ${UBUNTU_BASE_IMAGE} AS runtime

ARG QDRANT_SOURCE_REPOSITORY
ARG QDRANT_SOURCE_REF
ARG QDRANT_SOURCE_REVISION
ARG QDRANT_UPSTREAM_VERSION=unknown
ARG QDRANT_UPSTREAM_DIGEST=unknown
ARG QDRANT_IMAGE_VERSION
ARG UBUNTU_BASE_IMAGE
ARG UBUNTU_BASE_DIGEST=unknown
ARG UBUNTU_SERIES
ARG SOURCE_REPOSITORY=https://github.com/carvvf/qdrant-docker

LABEL org.opencontainers.image.title="Qdrant custom image"
LABEL org.opencontainers.image.description="Qdrant rebuilt from verified source on Ubuntu ${UBUNTU_SERIES}"
LABEL org.opencontainers.image.documentation="${SOURCE_REPOSITORY}"
LABEL org.opencontainers.image.source="${SOURCE_REPOSITORY}"
LABEL org.opencontainers.image.url="${SOURCE_REPOSITORY}"
LABEL org.opencontainers.image.version="${QDRANT_IMAGE_VERSION}"
LABEL io.github.carvvf.qdrant-docker.qdrant.source.repository="${QDRANT_SOURCE_REPOSITORY}"
LABEL io.github.carvvf.qdrant-docker.qdrant.source.ref="${QDRANT_SOURCE_REF}"
LABEL io.github.carvvf.qdrant-docker.qdrant.source.revision="${QDRANT_SOURCE_REVISION}"
LABEL io.github.carvvf.qdrant-docker.qdrant.upstream.version="${QDRANT_UPSTREAM_VERSION}"
LABEL io.github.carvvf.qdrant-docker.qdrant.upstream.digest="${QDRANT_UPSTREAM_DIGEST}"
LABEL io.github.carvvf.qdrant-docker.runtime.base.image="${UBUNTU_BASE_IMAGE}"
LABEL io.github.carvvf.qdrant-docker.runtime.base.digest="${UBUNTU_BASE_DIGEST}"

# Forces a fresh apt-get run on every build even when GHA layer caching would
# otherwise reuse this layer unchanged (same base digest, same Qdrant source
# revision): apt mirrors publish OS security patches far more often than the
# Ubuntu tag digest changes, and this layer is how those patches reach
# the image.
ARG CACHEBUST=unknown

ENV DEBIAN_FRONTEND=noninteractive
# Ubuntu ships Pebble outside dpkg, so apt upgrades cannot patch its embedded Go runtime.
# Qdrant starts through entrypoint.sh and does not use Pebble.
# hadolint ignore=DL3008
RUN --mount=type=bind,source=build/retry.sh,target=/mnt/retry.sh \
    sh /mnt/retry.sh apt-get update --error-on=any \
    && sh /mnt/retry.sh apt-get upgrade -y \
    && sh /mnt/retry.sh apt-get install -y --no-install-recommends ca-certificates libunwind8 tzdata \
    && rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/* \
    && rm -f /usr/bin/pebble

COPY --from=builder /qdrant/qdrant-bin /qdrant/qdrant
COPY --from=builder /qdrant/qdrant.spdx.json /qdrant/qdrant.spdx.json
COPY --from=builder /qdrant/config /qdrant/config
COPY --from=builder /qdrant/tools/entrypoint.sh /qdrant/entrypoint.sh
COPY --from=builder /static /qdrant/static

# Apache-2.0 requires redistributors to provide recipients a copy of the
# license. Ship Qdrant's own license text from the resolved source revision
# (not this repository's LICENSE, which covers this repository's own
# original content) outside the Qdrant runtime paths.
COPY --from=builder /qdrant/LICENSE /licenses/Apache-2.0.txt

# Keep the official image's root runtime contract: Ragtime's TLS guard and
# persistent-volume setup depend on it.
WORKDIR /qdrant
# hadolint ignore=DL3002
USER 0:0

ENV TZ=Etc/UTC \
    RUN_MODE=production \
    QDRANT__TELEMETRY_DISABLED=true

EXPOSE 6333 6334

CMD ["./entrypoint.sh"]
