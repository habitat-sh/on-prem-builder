#!/bin/bash
# Isolated provisioning checks. No installed services or /hab data are touched.
set -euo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export STORAGE_TEST_REPO=$repo STORAGE_TEST_ROOT=$work
cat >"$work/run" <<'RUNNER'
#!/bin/bash
set -euo pipefail
storage_root=$STORAGE_TEST_ROOT/hab
export PATH="$STORAGE_TEST_ROOT/bin:$PATH"
for function_name in storage_toml_string read_legacy_minio_bucket stop_storage_service start_artifact_storage start_frontend start_api start_api_proxy start_memcached; do
  sed -n "/^$function_name() {/,/^}/p" "$STORAGE_TEST_REPO/scripts/provision.sh"
done | sed "s|/hab|$storage_root|g" >"$STORAGE_TEST_ROOT/storage-functions"
source "$STORAGE_TEST_ROOT/storage-functions"
BLDR_ORIGIN=habitat BLDR_CHANNEL=test
MINIO_ACCESS_KEY=source-key MINIO_SECRET_KEY=source-secret MINIO_BUCKET=artifacts
# MINIO_ENDPOINT is deliberately unset: the hook starts its own local MinIO.
unset MINIO_ENDPOINT
complete_copy() {
  mkdir -p "$storage_root/svc/builder-seaweedfs/var/migration"
  printf '{"objects":1,"identity":{"destination_bucket":"artifacts","source_bucket":"artifacts","legacy_data_path":"%s/svc/builder-minio/data"}}\n' "$storage_root" >"$storage_root/svc/builder-seaweedfs/var/migration/complete.json"
  if [[ "$STORAGE_TEST_MODE" != missing-manifest ]]; then
    printf '[{"Key":"original-artifact"}]\n' >"$storage_root/svc/builder-seaweedfs/var/migration/source-manifest.json"
  fi
}
sudo() {
  printf '%s\n' "$*" >>"$STORAGE_TEST_ROOT/commands"
  if [[ "$1" == hab ]]; then
    shift
    if [[ "$1 $2 $3" == 'pkg install habitat/builder-seaweedfs' ]]; then
      case "$STORAGE_TEST_MODE" in migration-failure|source-unavailable) return 12 ;; esac
      case "$STORAGE_TEST_MODE" in
        skipped-hook|skipped-hook-mismatch|skipped-hook-no-config|skipped-hook-bad-config|populated|populated-legacy-config|fresh|completed|completed-no-config) ;;
        *) complete_copy ;;
      esac
    elif [[ "$1 $2 $3" == 'pkg path habitat/builder-seaweedfs' ]]; then
      printf '%s\n' "$storage_root/pkgs/seaweedfs"
    elif [[ "$1 $2 $3" == 'pkg exec core/jq-static' ]]; then
      shift 3; "$@"
    elif [[ "$1 $2 $3" == 'pkg exec habitat/builder-seaweedfs' ]]; then
      [[ "$STORAGE_TEST_MODE" != runtime-failure ]] || return 1
      shift 3; "$@"
    elif [[ "$1 $2" == 'svc stop' || "$1 $2" == 'svc start' ]]; then
      name=${3##*/}
      if [[ "$2" == stop ]]; then desired=down; else desired=up; fi
      printf '%s\n' "$desired" >"$STORAGE_TEST_ROOT/desired-$name"
      if [[ "$2 $name" == 'start builder-seaweedfs' ]]; then
        printf '%s\n' "$$" >"$storage_root/svc/builder-seaweedfs/PID"
      fi
    elif [[ "$1 $2" == 'svc load' ]]; then
      name=${3##*/}
      if [[ ! -f "$STORAGE_TEST_ROOT/desired-$name" ]]; then printf 'up\n' >"$STORAGE_TEST_ROOT/desired-$name"; fi
    fi
  elif [[ "$1" == install ]]; then
    command install -m 0640 "${@: -2}"
  else "$@"; fi
}
sleep() { :; }
init_datastore() { :; }
start_datastore() { :; }
set_pg_password() { :; }
configure() { echo configure >>"$STORAGE_TEST_ROOT/commands"; echo seaweedfs >"$storage_root/user/builder-api/config/user.toml"; }
generate_bldr_keys() { :; }
upload_ssl_certificate() { :; }
sed -n '/^start_builder() {/,/^}/p' "$STORAGE_TEST_REPO/scripts/provision.sh" >"$STORAGE_TEST_ROOT/start-builder"
source "$STORAGE_TEST_ROOT/start-builder"
start_builder
RUNNER

setup_case() {
  rm -rf "${work:?}/hab"
  : >"$work/commands"
  mkdir -p "$work/hab/sup/default/specs" "$work/hab/user/builder-api/config" \
    "$work/hab/svc/builder-seaweedfs/config" "$work/hab/pkgs/seaweedfs/hooks" "$work/bin"
  if [[ "$1" != missing-hook ]]; then touch "$work/hab/pkgs/seaweedfs/hooks/install"; fi
  printf 'up\n' >"$work/desired-builder-api"
  printf 'up\n' >"$work/desired-builder-api-proxy"
  printf 'touch "$STORAGE_TEST_ROOT/untrusted-executed"\nexit 99\n' >"$work/hab/svc/builder-seaweedfs/config/hook-helper.sh"
  rm -f "$work/untrusted-executed"
  printf '%s\n' '{"key_id":"probe-key","secret_key":"probe-secret","bucket_name":"artifacts","bind_address":"0.0.0.0","bind_port":9001}' \
    >"$work/hab/svc/builder-seaweedfs/config/service.json"
  cat >"$work/bin/aws" <<'AWS'
#!/bin/bash
set -euo pipefail
[[ "$AWS_ACCESS_KEY_ID" == probe-key && "$AWS_SECRET_ACCESS_KEY" == probe-secret ]]
[[ "$1" == --endpoint-url && "$2" == http://127.0.0.1:9001 ]]
while [[ "$1" != s3api ]]; do shift; done
printf 's3api %s\n' "$2" >>"$STORAGE_TEST_ROOT/commands"
case "$2" in
  head-bucket) exit 0 ;;
  list-objects-v2)
    if [[ "$STORAGE_TEST_MODE" == populated || "$STORAGE_TEST_MODE" == populated-legacy-config ]]; then printf '{"Contents":[{"Key":"existing"}]}\n'; else printf '{"Contents":[]}\n'; fi
    ;;
  get-object) [[ "$STORAGE_TEST_MODE" != artifact-read-failure && "$STORAGE_TEST_MODE" != completed && "$STORAGE_TEST_MODE" != completed-no-config ]] ;;
  *) exit 1 ;;
esac
AWS
  chmod +x "$work/bin/aws"
  printf 'original-minio-config\n' >"$work/hab/user/builder-api/config/user.toml"
  touch "$work/hab/sup/default/specs/builder-api.spec" "$work/hab/sup/default/specs/builder-api-proxy.spec"
  fixture_bucket=artifacts
  if [[ "$1" == skipped-hook-mismatch ]]; then fixture_bucket=legacy-artifacts; fi
  if [[ "$1" != fresh ]]; then
    mkdir -p "$work/hab/svc/builder-minio/data/$fixture_bucket" "$work/hab/user/builder-minio/config"
    printf 'original-minio-storage\n' >"$work/hab/svc/builder-minio/data/$fixture_bucket/object"
    printf 'bucket_name = "%s"\n# original-minio-credentials\n' "$fixture_bucket" >"$work/hab/user/builder-minio/config/user.toml"
    touch "$work/hab/sup/default/specs/builder-minio.spec"
    if [[ "$1" == completed || "$1" == completed-no-config ]]; then
      mkdir -p "$work/hab/svc/builder-seaweedfs/var/migration"
      printf '{"objects":1,"identity":{"destination_bucket":"artifacts","source_bucket":"artifacts","legacy_data_path":"%s/svc/builder-minio/data"}}\n' "$work/hab" >"$work/hab/svc/builder-seaweedfs/var/migration/complete.json"
      printf '[{"Key":"deleted-since-migration"}]\n' >"$work/hab/svc/builder-seaweedfs/var/migration/source-manifest.json"
    fi
  fi
  case "$1" in
    skipped-hook-no-config|completed-no-config)
      rm "$work/hab/user/builder-minio/config/user.toml"
      ;;
    skipped-hook-bad-config)
      printf 'bucket_name = "$(touch %s)"\n# original-minio-credentials\n' "$work/untrusted-executed" >"$work/hab/user/builder-minio/config/user.toml"
      ;;
    populated-legacy-config)
      mv "$work/hab/user/builder-minio/config/user.toml" "$work/hab/svc/builder-minio/user.toml"
      ;;
  esac
  export STORAGE_TEST_MODE=$1
}

for mode in migration-failure source-unavailable runtime-failure artifact-read-failure missing-hook missing-manifest skipped-hook skipped-hook-mismatch skipped-hook-no-config skipped-hook-bad-config; do
  echo "--- Failure preserves original API config and MinIO data: $mode"
  setup_case "$mode"
  if bash "$work/run" >"$work/output" 2>&1; then cat "$work/output"; exit 1; fi
  grep -q original-minio-config "$work/hab/user/builder-api/config/user.toml"
  grep -q original-minio-storage "$work/hab/svc/builder-minio/data/$fixture_bucket/object"
  if [[ "$mode" == skipped-hook-no-config ]]; then
    [[ ! -f "$work/hab/user/builder-minio/config/user.toml" ]]
  else
    grep -q original-minio-credentials "$work/hab/user/builder-minio/config/user.toml"
  fi
  if grep -Eq '^configure$|svc unload' "$work/commands"; then cat "$work/commands"; exit 1; fi
  [[ ! -f "$work/untrusted-executed" ]]
done

for mode in success fresh completed completed-no-config populated populated-legacy-config; do
  echo "--- Upgrade stops MinIO and completes install-hook migration before cutover: $mode"
  setup_case "$mode"
  bash "$work/run" >"$work/output" 2>&1
  grep -q seaweedfs "$work/hab/user/builder-api/config/user.toml"
  [[ $(tail -2 "$work/commands") == $'hab svc start habitat/builder-api\nhab svc start habitat/builder-api-proxy' ]]
  [[ $(cat "$work/desired-builder-api") == up && $(cat "$work/desired-builder-api-proxy") == up ]]
  [[ ! -f "$work/untrusted-executed" ]]
  grep -q '^s3api head-bucket$' "$work/commands"
  if grep -Eq 'svc (load|start) habitat/builder-minio' "$work/commands"; then exit 1; fi
  if grep -q 'enabled\|source_endpoint\|source_secret_key' "$work/hab/user/builder-seaweedfs/config/user.toml"; then exit 1; fi
  if [[ "$mode" != fresh ]]; then
    [[ $(cat "$work/desired-builder-minio") == down ]]
    grep -q original-minio-storage "$work/hab/svc/builder-minio/data/$fixture_bucket/object"
  fi
  case "$mode" in
    success) grep -q '^s3api get-object$' "$work/commands" ;;
    *) if grep -q '^s3api get-object$' "$work/commands"; then exit 1; fi ;;
  esac
done

cat >"$work/configure" <<'CONFIGURE'
#!/bin/bash
set -euo pipefail
source "$STORAGE_TEST_REPO/bldr.env.sample"
unset SEAWEEDFS_ACCESS_KEY SEAWEEDFS_SECRET_KEY SEAWEEDFS_BUCKET_NAME
if [[ "$1" == aws ]]; then
  S3_ENABLED=true S3_REGION=us-east-1 S3_ACCESS_KEY=aws-key S3_SECRET_KEY=aws-secret S3_BUCKET=aws-artifacts
  unset MINIO_ACCESS_KEY MINIO_SECRET_KEY MINIO_BUCKET MINIO_ENDPOINT
else
  S3_ENABLED=false MINIO_ACCESS_KEY=minio-key MINIO_SECRET_KEY=minio-secret MINIO_BUCKET=minio-artifacts
  unset S3_REGION S3_ACCESS_KEY S3_SECRET_KEY S3_BUCKET
fi
sed -n '/^configure() {/,/^}/p' "$STORAGE_TEST_REPO/scripts/provision.sh" |
  sed "s|/hab|$STORAGE_TEST_ROOT/configure-hab|g" >"$STORAGE_TEST_ROOT/configure-function"
source "$STORAGE_TEST_ROOT/configure-function"
user_toml_warn() { :; }
configure
CONFIGURE
for backend in aws seaweedfs; do
  echo "--- Configure $backend without the other backend's credentials"
  bash "$work/configure" "$backend"
  config=$work/configure-hab/user/builder-api/config/user.toml
  grep -Fq "backend = \"$backend\"" "$config"
  if [[ "$backend" == aws ]]; then
    grep -Fq 'key_id = "aws-key"' "$config"
    grep -Fq 'secret_key = "aws-secret"' "$config"
    grep -Fq 'bucket_name = "aws-artifacts"' "$config"
    grep -Fq 'endpoint = "us-east-1"' "$config"
  else
    grep -Fq 'key_id = "minio-key"' "$config"
    grep -Fq 'secret_key = "minio-secret"' "$config"
    grep -Fq 'bucket_name = "minio-artifacts"' "$config"
  fi
done
echo 'Storage provisioning tests passed.'
