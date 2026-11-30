#!/usr/bin/env bash
set -euo pipefail

# Runs the native Qdrant qualification that ragtime-rag-orch performs before it deploys a
# store image (NativeImageQualification in
# ../ragtime-rag-orch/src/ragtime_rag_orch/native_image_qualification.py), with the same
# container restrictions, the same command and the same version rule. An image the suite
# would refuse then fails this repository's CI instead of an operator's setup or update,
# after it had already become `latest`. When that module changes, change this script with
# it.
#
# The suite selects the newest `1.Y.Z-custom.N` tag and qualifies the part before the first
# hyphen. The tag is the image's org.opencontainers.image.version label (`1.20.2-local` for
# a local or pull-request candidate), which is what this script reads.

IMAGE_REF="${IMAGE_REF:-qdrant-custom:local}"
# What the suite accepts as qualification output before it stops reading.
OUTPUT_LIMIT=65536

fail() {
  printf '%s\n' "[Orchestrator qualification] $1" >&2
  exit 1
}

if ! docker image inspect "${IMAGE_REF}" >/dev/null 2>&1; then
  fail "Image not found: ${IMAGE_REF}. Run the local build task first."
fi

label="$(docker image inspect "${IMAGE_REF}" --format '{{index .Config.Labels "org.opencontainers.image.version"}}')"
version="${label%%-*}"
if [[ ! "${version}" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]]; then
  fail "org.opencontainers.image.version is '${label}', which does not start with a Qdrant version."
fi

if ! output="$(timeout 300 docker run --rm \
  --network none \
  --read-only \
  --cap-drop=ALL \
  --security-opt=no-new-privileges \
  --pids-limit=128 \
  --memory=256m \
  --entrypoint=/bin/bash \
  "${IMAGE_REF}" \
  -ec 'test -x /qdrant/entrypoint.sh; command -v openssl timeout >/dev/null; /qdrant/qdrant --version')"; then
  fail "The native checks failed: /qdrant/entrypoint.sh must be executable and openssl and timeout must be installed."
fi
if [ "${#output}" -gt "${OUTPUT_LIMIT}" ]; then
  fail "The native checks printed more than ${OUTPUT_LIMIT} characters."
fi
if ! grep -Eq "\\b${version//./\\.}\\b" <<<"${output}"; then
  fail "qdrant --version reports '${output}', not Qdrant ${version} from the image label."
fi

printf '%s\n' "[Orchestrator qualification] ${IMAGE_REF} qualifies as Qdrant ${version} for ragtime-rag-orch."
