#!/usr/bin/env bash
set -euo pipefail

# Starts the image the two ways ragtime-rag-orch deploys it with TLS, and checks what the
# suite relies on. tests/test-qdrant-image.sh covers the plaintext service; this covers:
#
# 1. The Compose TLS overlay and the single-node K3s chart (tools/ragtime_tls/storage_render.py
#    and k3s/chart/templates/qdrant.yaml): root with every capability dropped, a read-only
#    root filesystem, strict mode, the API key, and TLS on the existing ports from a
#    root-owned 0440 key under /qdrant/tls. 6333 must serve HTTPS only, the API must refuse
#    a request without the key, and 6334 must negotiate gRPC (ALPN h2) over a verified
#    handshake.
# 2. The three-node profile (src/ragtime_rag_orch/qdrant_cluster_profile.py), as its first
#    node: uid/gid 1000 with fsGroup 1000, a read-only root filesystem, cluster mode with
#    TLS on the peer port 6335 and enforced internal authentication, a 0440 key readable
#    through the group under /tls, and the suite's own probe, which runs openssl inside the
#    container. The probe command is copied from QdrantClusterProfile.probe.
#
# When the suite changes how it starts Qdrant, change this script with it.

IMAGE_REF="${IMAGE_REF:-qdrant-custom:local}"
API_KEY="qdrant-ci-tls-api-key-please-replace"
RUN_ID="${GITHUB_RUN_ID:-local}-$$"
NAME="qdrant-tls-test-${RUN_ID}"
CLUSTER_NAME="qdrant-cluster-test-${RUN_ID}"
COLLECTION_NAME="ci_tls_smoke"
work="$(mktemp -d)"
volumes=(
  "${NAME}-tls" "${NAME}-storage" "${NAME}-snapshots"
  "${CLUSTER_NAME}-tls" "${CLUSTER_NAME}-storage"
)

fail() {
  printf '%s\n' "[Qdrant TLS] $1" >&2
  exit 1
}

cleanup() {
  local status=$?
  if [ "${status}" -ne 0 ]; then
    for container in "${NAME}" "${CLUSTER_NAME}"; do
      if docker container inspect "${container}" >/dev/null 2>&1; then
        printf '%s\n' "[Qdrant TLS] ${container} logs after the failure:" >&2
        docker logs --tail 100 "${container}" >&2 || true
      fi
    done
  fi
  docker rm -f "${NAME}" "${CLUSTER_NAME}" >/dev/null 2>&1 || true
  docker volume rm "${volumes[@]}" >/dev/null 2>&1 || true
  rm -rf "${work}"
  exit "${status}"
}
trap cleanup EXIT

docker image inspect "${IMAGE_REF}" >/dev/null 2>&1 || fail "Image not found: ${IMAGE_REF}. Run the local build task first."

# Disposable material: a CA and one leaf for both deployments, named after both containers
# and 127.0.0.1, which the suite's probe verifies by address. clientAuth because cluster
# peers present the same certificate to each other.
openssl req -x509 -newkey rsa:2048 -nodes -keyout "${work}/ca.key" -out "${work}/ca.crt" \
  -subj "/CN=qdrant-ci-ca" -days 1 \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
  >/dev/null 2>&1
openssl req -newkey rsa:2048 -nodes -keyout "${work}/tls.key" -out "${work}/tls.csr" \
  -subj "/CN=${NAME}" >/dev/null 2>&1
printf '%s\n' \
  "subjectAltName=DNS:${NAME},DNS:${CLUSTER_NAME},DNS:localhost,IP:127.0.0.1" \
  "basicConstraints=critical,CA:FALSE" \
  "keyUsage=critical,digitalSignature,keyEncipherment" \
  "extendedKeyUsage=serverAuth,clientAuth" > "${work}/extensions"
openssl x509 -req -in "${work}/tls.csr" -CA "${work}/ca.crt" -CAkey "${work}/ca.key" \
  -CAcreateserial -out "${work}/tls.crt" -days 1 -extfile "${work}/extensions" >/dev/null 2>&1

# Copies the material into a volume owned root:<group> with mode 0440, as the suite mounts
# it: a Kubernetes Secret with defaultMode 0440, readable by its root owner, or by the
# fsGroup where the pod runs as another user.
prepare_tls() {
  local volume="$1" group="$2"
  docker volume create "${volume}" >/dev/null
  docker run --rm --network none --user 0:0 \
    --mount "type=bind,src=${work},dst=/src,readonly" \
    --mount "type=volume,src=${volume},dst=/tls" \
    --entrypoint /bin/sh "${IMAGE_REF}" \
    -ec "cp /src/ca.crt /src/tls.crt /src/tls.key /tls/ && chown 0:${group} /tls/* && chmod 0440 /tls/*"
}

host_port() {
  docker port "$1" "$2/tcp" | sed -n 's/.*:\([0-9][0-9]*\)$/\1/p' | head -n 1
}

https() {
  curl --silent --show-error --cacert "${work}/ca.crt" --max-time 5 "$@"
}

wait_until() {
  local description="$1"
  shift
  for _ in $(seq 1 60); do
    if "$@" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  fail "${description} did not happen in time."
}

# Requires a verified TLS handshake on 127.0.0.1:<port> whose openssl output also matches
# <pattern>, retrying for up to 30 seconds: a listener can open a moment after the HTTP
# readiness the other checks wait for, as the peer port once did in CI. When it never
# succeeds, the last openssl output is shown so the cause is in the log.
require_handshake() {
  local description="$1" port="$2" pattern="$3" output=""
  shift 3
  for _ in $(seq 1 30); do
    output="$(openssl s_client -connect "127.0.0.1:${port}" -servername localhost \
      -CAfile "${work}/ca.crt" -verify_return_error -verify_ip 127.0.0.1 "$@" </dev/null 2>&1 || true)"
    if grep -q 'Verify return code: 0 (ok)' <<<"${output}" && grep -q -- "${pattern}" <<<"${output}"; then
      return 0
    fi
    sleep 1
  done
  printf '%s\n' "[Qdrant TLS] Last openssl output for port ${port}:" >&2
  tail -n 25 <<<"${output}" >&2
  fail "${description}"
}

exercise_collection() {
  local port="$1"
  https --fail -H "api-key: ${API_KEY}" -X PUT "https://127.0.0.1:${port}/collections/${COLLECTION_NAME}" \
    -H 'Content-Type: application/json' --data '{"vectors":{"size":4,"distance":"Cosine"}}' \
    | jq -e '.status == "ok" and .result == true' >/dev/null
  https --fail -H "api-key: ${API_KEY}" -X PUT "https://127.0.0.1:${port}/collections/${COLLECTION_NAME}/points?wait=true" \
    -H 'Content-Type: application/json' --data '{"points":[{"id":1,"vector":[0.1,0.2,0.3,0.4],"payload":{"source":"ci"}}]}' \
    | jq -e '.status == "ok"' >/dev/null
  https --fail -H "api-key: ${API_KEY}" -X POST "https://127.0.0.1:${port}/collections/${COLLECTION_NAME}/points/count" \
    -H 'Content-Type: application/json' --data '{"exact":true}' \
    | jq -e '.status == "ok" and .result.count == 1' >/dev/null
}

# 1. Compose TLS overlay and single-node K3s chart.
prepare_tls "${NAME}-tls" 0
docker volume create "${NAME}-storage" >/dev/null
docker volume create "${NAME}-snapshots" >/dev/null
docker run -d --name "${NAME}" --hostname "${NAME}" \
  --read-only \
  --cap-drop ALL \
  --security-opt no-new-privileges:true \
  --pids-limit 256 \
  --memory 1g \
  --ulimit nofile=65535:65535 \
  --tmpfs /tmp:rw,noexec,nosuid,nodev,size=128m \
  --mount "type=volume,src=${NAME}-storage,dst=/qdrant/storage" \
  --mount "type=volume,src=${NAME}-snapshots,dst=/qdrant/snapshots" \
  --mount "type=volume,src=${NAME}-tls,dst=/qdrant/tls,readonly" \
  -e "QDRANT__SERVICE__API_KEY=${API_KEY}" \
  -e QDRANT__TELEMETRY_DISABLED=true \
  -e QDRANT_INIT_FILE_PATH=/qdrant/storage/.qdrant-initialized \
  -e QDRANT__STORAGE__COLLECTION__STRICT_MODE__ENABLED=true \
  -e QDRANT__STORAGE__COLLECTION__STRICT_MODE__UNINDEXED_FILTERING_RETRIEVE=false \
  -e QDRANT__STORAGE__COLLECTION__STRICT_MODE__UNINDEXED_FILTERING_UPDATE=false \
  -e QDRANT__SERVICE__ENABLE_TLS=true \
  -e QDRANT__TLS__CERT=/qdrant/tls/tls.crt \
  -e QDRANT__TLS__KEY=/qdrant/tls/tls.key \
  -e QDRANT__TLS__CA_CERT=/qdrant/tls/ca.crt \
  -p 127.0.0.1::6333 \
  -p 127.0.0.1::6334 \
  "${IMAGE_REF}" >/dev/null
http_port="$(host_port "${NAME}" 6333)"
grpc_port="$(host_port "${NAME}" 6334)"
if [ -z "${http_port}" ] || [ -z "${grpc_port}" ]; then
  fail "Could not determine the published Qdrant ports."
fi

wait_until "HTTPS /readyz on 6333" https --fail "https://127.0.0.1:${http_port}/readyz"
if curl --silent --max-time 3 --output /dev/null "http://127.0.0.1:${http_port}/readyz"; then
  fail "6333 answered plaintext HTTP while TLS is enabled."
fi
status="$(https --output /dev/null --write-out '%{http_code}' "https://127.0.0.1:${http_port}/collections")"
case "${status}" in
  401 | 403) ;;
  *) fail "GET /collections without the API key answered ${status}, not 401 or 403." ;;
esac
exercise_collection "${http_port}"
# ALPN h2, as a gRPC client negotiates it.
require_handshake "6334 did not negotiate gRPC (ALPN h2) over a verified TLS handshake." \
  "${grpc_port}" '^ALPN protocol: h2$' -alpn h2
docker rm -f "${NAME}" >/dev/null
printf '%s\n' "[Qdrant TLS] Single-node TLS (Compose overlay, K3s chart) passed."

# 2. Three-node profile, first node. The volume is handed to uid 1000 first, as fsGroup does.
prepare_tls "${CLUSTER_NAME}-tls" 1000
docker volume create "${CLUSTER_NAME}-storage" >/dev/null
docker run --rm --network none --user 0:0 \
  --mount "type=volume,src=${CLUSTER_NAME}-storage,dst=/qdrant/storage" \
  --entrypoint /bin/chown "${IMAGE_REF}" 1000:1000 /qdrant/storage
docker run -d --name "${CLUSTER_NAME}" --hostname "${CLUSTER_NAME}" \
  --user 1000:1000 \
  --read-only \
  --cap-drop ALL \
  --security-opt no-new-privileges:true \
  --memory 1g \
  --tmpfs /tmp:rw,noexec,nosuid,nodev,size=64m \
  --mount "type=volume,src=${CLUSTER_NAME}-storage,dst=/qdrant/storage" \
  --mount "type=volume,src=${CLUSTER_NAME}-tls,dst=/tls,readonly" \
  -e "QDRANT__SERVICE__API_KEY=${API_KEY}" \
  -e QDRANT__SERVICE__ENABLE_TLS=true \
  -e QDRANT__SERVICE__ENFORCE_INTERNAL_AUTH=true \
  -e QDRANT__CLUSTER__ENABLED=true \
  -e QDRANT__CLUSTER__P2P__PORT=6335 \
  -e QDRANT__CLUSTER__P2P__ENABLE_TLS=true \
  -e QDRANT__TLS__CERT=/tls/tls.crt \
  -e QDRANT__TLS__KEY=/tls/tls.key \
  -e QDRANT__TLS__CA_CERT=/tls/ca.crt \
  -e QDRANT__STORAGE__STORAGE_PATH=/qdrant/storage \
  -e QDRANT__STORAGE__SNAPSHOTS_PATH=/qdrant/storage/snapshots \
  -e QDRANT_INIT_FILE_PATH=/qdrant/storage/.qdrant-initialized \
  -e QDRANT__TELEMETRY_DISABLED=true \
  -p 127.0.0.1::6333 \
  -p 127.0.0.1::6335 \
  --entrypoint /bin/bash \
  "${IMAGE_REF}" \
  -eu -c "exec /qdrant/entrypoint.sh --uri \"https://${CLUSTER_NAME}:6335\"" >/dev/null
http_port="$(host_port "${CLUSTER_NAME}" 6333)"
peer_port="$(host_port "${CLUSTER_NAME}" 6335)"
if [ -z "${http_port}" ] || [ -z "${peer_port}" ]; then
  fail "Could not determine the published Qdrant ports."
fi

# QdrantClusterProfile.probe, verbatim apart from the path placeholder.
probe_template="$(cat <<'EOF'
set -euo pipefail
response=$(mktemp /tmp/qdrant-health.XXXXXX)
trap 'rm -f "$response"' EXIT
printf "GET @PATH@ HTTP/1.1\r\nHost: localhost\r\napi-key: %s\r\nConnection: close\r\n\r\n" "$QDRANT__SERVICE__API_KEY" | timeout 4 openssl s_client -connect 127.0.0.1:6333 -quiet -verify_return_error -verify_ip 127.0.0.1 -CAfile /tls/ca.crt > "$response"
grep -qE "^HTTP/1\.[01] 200[[:space:]]" "$response"
EOF
)"
suite_probe() {
  docker exec "${CLUSTER_NAME}" /bin/bash -c "${probe_template//@PATH@/$1}"
}

wait_until "The suite's /readyz probe" suite_probe /readyz
suite_probe /livez >/dev/null 2>&1 || fail "The suite's /livez probe failed."
https --fail -H "api-key: ${API_KEY}" "https://127.0.0.1:${http_port}/cluster" \
  | jq -e '.result.status == "enabled" and (.result.peers | length) == 1' >/dev/null \
  || fail "GET /cluster does not report cluster mode with one peer."
exercise_collection "${http_port}"
require_handshake "The peer port 6335 did not complete a verified TLS handshake." \
  "${peer_port}" 'Verify return code: 0 (ok)'
printf '%s\n' "[Qdrant TLS] Three-node profile (first node, uid 1000) passed."

printf '%s\n' "[Qdrant TLS] ${IMAGE_REF} serves the suite's TLS deployments."
