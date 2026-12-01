#!/bin/bash
# Ensure the labring-fix/cache images exist for every k8s version this build needs.
#
# Reads the (version,arch) matrix from $MATRIX (JSON, same shape as the
# resolve-versions-arch output: {"include":[{"version":"1.35.11","arch":"amd64"},...]}).
# For each version, checks ghcr.io/labring-fix/cache:kubernetes-v<version>-amd64/arm64.
#
# - If all exist, exits 0 immediately (no PAT needed).
# - If any are missing:
#     - with $CACHE_DISPATCH_PAT set: dispatches the cache "kube" workflow and
#       polls GHCR until the missing tags appear (up to 2h), then exits 0.
#     - without it: fails with a clear message (run the cache kube workflow
#       manually, or add a fine-grained PAT with Actions read/write on
#       labring-fix/cache as the CACHE_DISPATCH_PAT secret in labring-fix/runtime).
set -euo pipefail

CACHE_REPO="labring-fix/cache"
CACHE_WORKFLOW_ID="425041980"  # "kube" workflow in labring-fix/cache

# versions to check (unique, without leading v)
VERSIONS=$(echo "${MATRIX:-}" | jq -r '.include[].version' | sort -u)
if [ -z "$VERSIONS" ]; then
  echo "ensure-cache: no versions in matrix, nothing to check"
  exit 0
fi

# anonymous GHCR token for the (public) cache repo
ghcr_token() {
  curl -s "https://ghcr.io/token?service=ghcr.io&scope=repository:${CACHE_REPO}:pull" | jq -r .token
}

# check one cache tag; exit 0 if the manifest exists
cache_tag_exists() {
  local tag="$1"
  local token="$2"
  local code
  code=$(curl -s -o /dev/null -w "%{http_code}" \
    -H "Authorization: Bearer $token" \
    -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json" \
    "https://ghcr.io/v2/${CACHE_REPO}/manifests/${tag}")
  [ "$code" = "200" ]
}

# print the missing cache tags (space-separated, empty if none)
missing_tags() {
  local token="$1"
  local missing=""
  local v arch tag
  for v in $VERSIONS; do
    for arch in amd64 arm64; do
      tag="kubernetes-v${v}-${arch}"
      if ! cache_tag_exists "$tag" "$token"; then
        missing="$missing $tag"
      fi
    done
  done
  echo "$missing"
}

TOKEN=$(ghcr_token)
MISSING=$(missing_tags "$TOKEN")
if [ -z "$MISSING" ]; then
  echo "ensure-cache: all cache images present for versions: $(echo $VERSIONS | tr '\n' ' ')"
  exit 0
fi

echo "ensure-cache: missing cache images:$MISSING"

if [ -z "${CACHE_DISPATCH_PAT:-}" ]; then
  echo "ensure-cache: ERROR: cache images are missing and no CACHE_DISPATCH_PAT secret is set." >&2
  echo "ensure-cache: Run the 'kube' workflow in labring-fix/cache first, or add a fine-grained PAT" >&2
  echo "ensure-cache: (Actions read/write on labring-fix/cache) as the CACHE_DISPATCH_PAT secret in labring-fix/runtime." >&2
  exit 1
fi

echo "ensure-cache: dispatching cache kube workflow (ID $CACHE_WORKFLOW_ID)..."
GH_TOKEN="$CACHE_DISPATCH_PAT" gh workflow run "$CACHE_WORKFLOW_ID" --repo "$CACHE_REPO" --ref main

echo "ensure-cache: waiting for missing cache images (up to 2h, polling every 3m)..."
for i in $(seq 1 40); do
  sleep 180
  TOKEN=$(ghcr_token)
  MISSING=$(missing_tags "$TOKEN")
  if [ -z "$MISSING" ]; then
    echo "ensure-cache: all cache images are now present."
    exit 0
  fi
  echo "ensure-cache: still waiting (${i}/40), missing:$MISSING"
done

echo "ensure-cache: ERROR: timed out waiting for cache images:$MISSING" >&2
exit 1
