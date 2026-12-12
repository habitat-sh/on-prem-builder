#!/bin/bash
# Test provisioning configuration and service flow without modifying /hab.
set -euo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export STORAGE_TEST_REPO=$repo STORAGE_TEST_ROOT=$work

cat >"$work/run" <<'RUNNER'
#!/bin/bash
set -euo pipefail
source "$STORAGE_TEST_REPO/bldr.env.sample"
unset MINIO_ENDPOINT MINIO_ACCESS_KEY MINIO_SECRET_KEY MINIO_BUCKET
BLDR_CHANNEL=test
for name in configure user_toml_warn start_builder start_seaweedfs start_frontend start_api start_api_proxy start_memcached; do
  sed -n "/^$name() {/,/^}/p" "$STORAGE_TEST_REPO/scripts/provision.sh"
done | sed "s|/hab|$STORAGE_TEST_ROOT/hab|g" >"$STORAGE_TEST_ROOT/functions"
source "$STORAGE_TEST_ROOT/functions"
sudo() {
  printf '%s\n' "$*" >>"$STORAGE_TEST_ROOT/commands"
  [[ "$1 $2" == "hab svc" ]] || { echo "Unexpected command: $*" >&2; return 1; }
  if [[ "$2 $3" == "svc load" && "$4" == */builder-seaweedfs ]]; then
    [[ -f "$STORAGE_TEST_ROOT/hab/user/builder-seaweedfs/config/user.toml" ]]
    [[ -f "$STORAGE_TEST_ROOT/hab/user/builder-api/config/user.toml" ]]
  fi
}
sleep() { :; }
init_datastore() { :; }
start_datastore() { :; }
set_pg_password() { :; }
generate_bldr_keys() { :; }
upload_ssl_certificate() { :; }

case "$1" in
  aws)
    S3_ENABLED=true S3_REGION=us-east-1 S3_ACCESS_KEY=aws-key S3_SECRET_KEY=aws-secret S3_BUCKET=aws-artifacts
    unset SEAWEEDFS_ENDPOINT SEAWEEDFS_ACCESS_KEY SEAWEEDFS_SECRET_KEY SEAWEEDFS_BUCKET_NAME
    configure
    ;;
  artifactory)
    ARTIFACTORY_ENABLED=true ARTIFACTORY_API_URL=http://artifactory:8081 ARTIFACTORY_API_KEY=artifact-key ARTIFACTORY_REPO=artifacts
    configure
    ;;
  frontend)
    FRONTEND_INSTALL=1 SEAWEEDFS_ENDPOINT=http://backend:9000
    configure
    ;;
  workflow)
    start_builder
    ;;
  workflow-override)
    BLDR_SEAWEEDFS_ORIGIN=storage BLDR_SEAWEEDFS_CHANNEL=storage-test
    start_builder
    ;;
  local)
    configure
    ;;
esac
RUNNER

for mode in local aws artifactory frontend workflow workflow-override; do
  echo "--- Provisioning: $mode"
  rm -rf "${work:?}/hab"
  : >"$work/commands"
  mkdir -p "$work/hab/user/builder-minio/config" "$work/hab/svc/builder-minio/data"
  printf 'bucket_name = "legacy-artifacts"\n' >"$work/hab/user/builder-minio/config/user.toml"
  printf 'legacy configuration\n' >"$work/hab/svc/builder-minio/user.toml"
  printf 'original artifact\n' >"$work/hab/svc/builder-minio/data/artifact"
  legacy_hash=$(sha256sum <"$work/hab/user/builder-minio/config/user.toml")
  deprecated_hash=$(sha256sum <"$work/hab/svc/builder-minio/user.toml")
  artifact_hash=$(sha256sum <"$work/hab/svc/builder-minio/data/artifact")
  bash "$work/run" "$mode" >"$work/output" 2>&1 || { cat "$work/output"; exit 1; }
  [[ "$legacy_hash" == "$(sha256sum <"$work/hab/user/builder-minio/config/user.toml")" ]]
  [[ "$deprecated_hash" == "$(sha256sum <"$work/hab/svc/builder-minio/user.toml")" ]]
  [[ "$artifact_hash" == "$(sha256sum <"$work/hab/svc/builder-minio/data/artifact")" ]]
  api=$work/hab/user/builder-api/config/user.toml
  storage=$work/hab/user/builder-seaweedfs/config/user.toml
  case "$mode" in
    aws)
      [[ ! -f "$storage" ]]
      grep -Fq 'backend = "aws"' "$api"
      grep -Fq 'key_id = "aws-key"' "$api"
      grep -Fq 'secret_key = "aws-secret"' "$api"
      grep -Fq 'bucket_name = "aws-artifacts"' "$api"
      ;;
    artifactory)
      [[ ! -f "$storage" ]]
      grep -Fq 'features_enabled = "ARTIFACTORY"' "$api"
      ;;
    frontend)
      [[ ! -f "$storage" ]]
      grep -Fq 'endpoint = "http://backend:9000"' "$api"
      ;;
    *)
      grep -Fq 'backend = "seaweedfs"' "$api"
      grep -Fq 'endpoint = "http://localhost:9000"' "$api"
      grep -Fq 'key_id = "depot"' "$storage"
      grep -Fq 'bucket_name = "habitat-builder-artifact-store.local"' "$storage"
      grep -Fq 'bind_address = "0.0.0.0"' "$storage"
      ;;
  esac
  case "$mode" in
    workflow|workflow-override)
      origin=habitat channel=test
      if [[ "$mode" == workflow-override ]]; then origin=storage channel=storage-test; fi
      grep -Fq "hab svc load $origin/builder-seaweedfs --channel $channel --force" "$work/commands"
      grep -Fq "hab svc start $origin/builder-seaweedfs" "$work/commands"
      grep -Fq 'hab svc start habitat/builder-api' "$work/commands"
      grep -Fq 'hab svc start habitat/builder-api-proxy' "$work/commands"
      if grep -Eq 'builder-minio|pkg install|s3api' "$work/commands"; then exit 1; fi
      ;;
    *) [[ ! -s "$work/commands" ]] ;;
  esac
done
bash "$repo/scripts/provision.sh" --help >"$work/help"
grep -q -- '--install-seaweedfs' "$work/help"
grep -q -- '--install-minio' "$work/help"
echo 'Storage provisioning tests passed.'
