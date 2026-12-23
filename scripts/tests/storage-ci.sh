#!/bin/bash
# Fresh-install CI entry point; run as root on a disposable systemd host.
set -euo pipefail
umask 077

if ((EUID != 0)); then
  echo 'Run this test as root on a disposable host.' >&2
  exit 1
fi
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$repo"
# shellcheck disable=SC1091
source ./bldr.env
export HAB_LICENSE=accept
export HAB_ORIGIN=storage-validation
export TEST_LAYOUT=single-node
export STATE_DIR="${RUNNER_TEMP:-/tmp}/on-prem-storage-ci"
[[ ! -e "$STATE_DIR" ]]
fixture=""
cleanup() {
  local status=$?
  if ((status != 0)) && command -v hab >/dev/null 2>&1; then hab svc status || true; fi
  if [[ -n "$fixture" ]]; then rm -rf "$fixture"; fi
  exit "$status"
}
trap cleanup EXIT

# Diagnose registry authentication without logging credentials or response bodies.
echo 'Registry authentication diagnostics (before installation):'
if [[ -n "${HAB_AUTH_TOKEN:-}" ]]; then
  echo 'Public Builder token: present'
else
  echo 'Public Builder token: missing or empty'
fi
if bash -c '[[ -n "${HAB_AUTH_TOKEN:-}" ]]'; then
  echo 'Public Builder token inherited by child processes: yes'
else
  echo 'Public Builder token inherited by child processes: no'
fi
if [[ "${HAB_AUTH_TOKEN:-}" == *[[:space:]]* ]]; then
  echo 'Public Builder token contains whitespace: yes (check the repository secret)'
else
  echo 'Public Builder token contains whitespace: no'
fi
# Match the worker/installer transition: the test URL is local, but install.sh
# reloads bldr.env for public package downloads.
HAB_BLDR_URL=http://localhost bash -c '
  source ./bldr.env
  if [[ "${HAB_BLDR_URL%/}" == https://bldr.habitat.sh ]]; then
    echo "Installer registry after sourcing bldr.env: public Builder"
  else
    echo "Installer registry after sourcing bldr.env: custom endpoint"
  fi
  if [[ -n "${HAB_AUTH_TOKEN:-}" ]]; then
    echo "Installer token after sourcing bldr.env: present"
  else
    echo "Installer token after sourcing bldr.env: missing or empty"
  fi
'
for proxy in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy; do
  if [[ -n "${!proxy:-}" ]]; then echo "$proxy: configured"; fi
done
# Probe the same metadata endpoint as the default stable CLI bootstrap. Restrict
# this diagnostic to public Builder so credentials aren't sent to another host.
if [[ "${HAB_BLDR_URL%/}" == https://bldr.habitat.sh && -n "${HAB_AUTH_TOKEN:-}" ]]; then
  (
    header=$(mktemp)
    trap 'rm -f "$header"' EXIT
    printf 'Authorization: Bearer %s\n' "$HAB_AUTH_TOKEN" >"$header"
    curl_status=0
    http_status=$(curl --silent --show-error --connect-timeout 10 --max-time 30 \
      --header "@$header" --output /dev/null --write-out '%{http_code}' \
      'https://bldr.habitat.sh/v1/depot/channels/chef/stable/pkgs/hab/latest?target=x86_64-linux') || curl_status=$?
    printf 'Public chef/hab stable metadata probe: HTTP %s, curl exit %s\n' "$http_status" "$curl_status"
  )
fi

HAB_BLDR_URL=http://localhost bash scripts/tests/storage-e2e.sh install-fresh

# Configure only this disposable installation; the customer installer is unchanged.
install -d -o hab -g hab -m 0700 /hab/svc/builder-api/var/ci-token
cat >> /hab/user/builder-api/config/user.toml <<'CONFIG'

[provision]
auto_provision_account = true
username = "storage-ci"
email = "storage-ci@example.invalid"
origins = ["storage-validation"]
channels = ["stable"]
token_path = "/hab/svc/builder-api/var/ci-token"
CONFIG
# Habitat restarts the API when user.toml changes. Wait for actual provisioning.
token_file=/hab/svc/builder-api/var/ci-token/HAB_AUTH_TOKEN
for ((attempt=0; attempt<120; attempt++)); do
  if [[ -s "$token_file" ]]; then break; fi
  sleep 2
done
if [[ ! -s "$token_file" ]]; then
  echo 'Builder did not provision the CI account/token. Check package provisioning support.' >&2
  exit 1
fi
chmod 0600 "$token_file"

# Build a signed dependency-free fixture with the normal root key cache/results.
hab origin key generate "$HAB_ORIGIN"
fixture=$(mktemp -d /tmp/on-prem-storage-fixture.XXXXXXXX)
mkdir -p "$fixture/habitat"
cat > "$fixture/habitat/plan.sh" <<'PLAN'
pkg_name=storage-ci-artifact
pkg_origin=storage-validation
pkg_version=1.0.0
pkg_maintainer="Storage CI <storage-ci@example.invalid>"
pkg_license=('Apache-2.0')
pkg_deps=()
pkg_build_deps=()
do_download() { return 0; }
do_verify() { return 0; }
do_unpack() { return 0; }
do_build() { return 0; }
do_strip() { return 0; }
do_install() {
  mkdir -p "$pkg_prefix/share"
  dd if=/dev/urandom of="$pkg_prefix/share/artifact-data" bs=1048576 count=1
}
PLAN
studio_version=$(hab --version | awk '{print $2}' | cut -d/ -f1)
hab pkg install "chef/hab-studio/$studio_version" --channel base
hab pkg build --keys "$HAB_ORIGIN" "$fixture"
# shellcheck disable=SC1091
source results/last_build.env
: "${pkg_artifact:?Habitat build did not record an artifact filename}"
export TEST_ARTIFACT="$repo/results/$pkg_artifact"
key_name=$(hab pkg info --json "$TEST_ARTIFACT" | jq -er '.key_name')
export ORIGIN_PUBLIC_KEY="/hab/cache/keys/$key_name.pub"
test -r "$ORIGIN_PUBLIC_KEY"

# All five services must be desired up and actually running before upload.
for service in builder-datastore builder-seaweedfs builder-memcached builder-api builder-api-proxy; do
  ready=false
  for ((attempt=0; attempt<120; attempt++)); do
    if hab svc status "${BLDR_ORIGIN}/$service" | awk \
      'NR > 1 && $3 == "up" && $4 == "up" { found=1 } END { exit !found }'; then
      ready=true
      break
    fi
    sleep 2
  done
  if [[ "$ready" != true ]]; then
    echo "$service did not become ready." >&2
    exit 1
  fi
done

export HAB_BLDR_URL=http://localhost
HAB_AUTH_TOKEN=$(cat "$token_file")
export HAB_AUTH_TOKEN
# Mask the generated local token as well as the registry secret.
if [[ "${GITHUB_ACTIONS:-}" == true ]]; then printf '::add-mask::%s\n' "$HAB_AUTH_TOKEN"; fi
bash scripts/tests/storage-e2e.sh verify-fresh
